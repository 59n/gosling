@preconcurrency import CoreBluetooth

// The delegate methods are nonisolated because CoreBluetooth's protocols are
// nonisolated, while all Strap state is main-actor state (the class is
// @MainActor). The central manager runs on the main queue (queue: nil), so
// these callbacks genuinely arrive on main; assumeIsolated tells the compiler
// what we know at runtime, and each body hops onto the actor explicitly.
extension Strap: CBCentralManagerDelegate {
    /// What a restored session should do, decided from what iOS handed
    /// back in ``centralManager(_:willRestoreState:)``. Pure: no
    /// CoreBluetooth involved, so the decision is testable without a
    /// phone (see StrapRestoreTests).
    enum RestoreDecision: Equatable {
        /// iOS restored a LIVE link to the target strap: reattach,
        /// rediscover the services and characteristics, resubscribe, and
        /// the normal hello re-fires on the fresh session.
        case adoptConnected
        /// iOS restored the strap but the link is down: connect. A pending
        /// connect never times out on iOS, which is exactly what an
        /// overnight background link needs.
        case adoptReconnect
        /// Not our strap (or no target yet): ignore the restoration.
        case ignore
    }

    /// One peripheral iOS handed back in a restoration: its identifier and
    /// whether its link is up.
    struct RestoredStrap: Sendable {
        let identifier: String
        let isConnected: Bool
    }

    /// The pure restore decision: from the restored peripherals and the
    /// target identifier, decide what to do. Split out of the delegate so
    /// the logic is testable without CoreBluetooth. Nonisolated because it
    /// is pure: no strap state, no main-actor dependency.
    nonisolated static func restoreDecision(
        restored: [RestoredStrap],
        target: String?
    ) -> RestoreDecision {
        guard let target,
              let match = restored.first(where: { $0.identifier == target })
        else { return .ignore }
        return match.isConnected ? .adoptConnected : .adoptReconnect
    }

    /// State restoration: iOS relaunching a backgrounded app hands the
    /// strap back here instead of letting the link die with the old
    /// process. Only fires when the central manager was created with a
    /// restore identifier (``restoreIdentifier``).
    nonisolated public func centralManager(_ central: CBCentralManager, willRestoreState state: [String: Any]) {
        // Pull the peripherals out before the actor hop: the raw state
        // dictionary is not Sendable, the peripheral list is. The
        // nonisolated(unsafe) is honest: CoreBluetooth hands these over on
        // the main queue, and the closure below runs on the same queue.
        nonisolated(unsafe) let restoredPeripherals = state[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral] ?? []
        MainActor.assumeIsolated {
            let target = wantedIdentifier
            let restored = restoredPeripherals
                .map { RestoredStrap(identifier: $0.identifier.uuidString, isConnected: $0.state == .connected) }
            let decision = Self.restoreDecision(restored: restored, target: target)
            guard decision != .ignore,
                  let p = restoredPeripherals.first(where: { $0.identifier.uuidString == target })
            else { return }
            // iOS delivers the restoration BEFORE the manager reports
            // poweredOn, and refuses commands sent before that (connect,
            // discovery and scan calls are dropped as API misuse). So only
            // adopt the peripheral here; centralManagerDidUpdateState
            // reattaches or reconnects it once Bluetooth is on.
            p.delegate = self
            wantedPeripheral = p
            setPhase(.connecting)
        }
    }

    /// Takes over a peripheral whose link survived a state restoration:
    /// the same bookkeeping as ``centralManager(_:didConnect:)``, which
    /// does not fire for a link that never dropped, plus a reset of the
    /// per-session buffers. Characteristic discovery re-fires the hello.
    @MainActor private func reattachRestored(_ p: CBPeripheral) {
        peripheral = p
        connectedIdentifier = p.identifier.uuidString
        fragmentBuffers = [:]
        writeChar = nil
        consoleInChar = nil
        pendingConsoleWrites = []
        helloSent = false
        clockedThisLink = false
        setPhase(.connected)
        refreshBond()
        p.discoverServices(nil)
    }

    nonisolated public func centralManagerDidUpdateState(_ central: CBCentralManager) {
        MainActor.assumeIsolated {
            guard central.state == .poweredOn, let wanted = wantedIdentifier else { return }
            // A peripheral adopted from a state restoration (or from an
            // earlier connect on this manager) comes first: reattach a link
            // that is still up, connect one that is down.
            if let adopted = wantedPeripheral, adopted.identifier.uuidString == wanted {
                switch Self.restoreDecision(
                    restored: [RestoredStrap(identifier: wanted, isConnected: adopted.state == .connected)],
                    target: wanted) {
                case .adoptConnected: reattachRestored(adopted)
                case .adoptReconnect: central.connect(adopted)
                case .ignore: break
                }
                return
            }
            // A strap this device connected to before is cached by iOS: retrieve
            // it directly (no scan needed, instant connect). Only scan when the
            // cache does not know it, and stop the scan the moment it answers.
            if let uuid = UUID(uuidString: wanted),
               let cached = central.retrievePeripherals(withIdentifiers: [uuid]).first {
                wantedPeripheral = cached
                cached.delegate = self
                central.connect(cached)
            } else {
                central.scanForPeripherals(withServices: [Channel.service],
                                           options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
            }
        }
    }

    nonisolated public func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        MainActor.assumeIsolated {
            guard peripheral.identifier.uuidString == wantedIdentifier else { return }
            central.stopScan()
            wantedPeripheral = peripheral
            peripheral.delegate = self
            central.connect(peripheral)
        }
    }

    nonisolated public func centralManager(_ central: CBCentralManager, didConnect p: CBPeripheral) {
        MainActor.assumeIsolated {
            peripheral = p
            connectedIdentifier = p.identifier.uuidString
            setPhase(.connected)
            refreshBond()
            // Discover EVERYTHING, not just the fd4b service: asking for
            // [Channel.service] alone means 180D can never appear in
            // `p.services` and the 2A37 live-HR branch below goes dead.
            // Full discovery costs one extra discovery pass per connect and
            // buys the standard HR channel as a second live-HR path.
            p.discoverServices(nil)
        }
    }

    nonisolated public func centralManager(_ central: CBCentralManager, didFailToConnect p: CBPeripheral, error: Error?) {
        MainActor.assumeIsolated {
            setPhase(.failed(error?.localizedDescription ?? "connect failed"))
            onDisconnect?(error)
        }
    }

    nonisolated public func centralManager(_ central: CBCentralManager, didDisconnectPeripheral p: CBPeripheral, error: Error?) {
        MainActor.assumeIsolated {
            writeChar = nil
            helloSent = false
            clockedThisLink = false
            historySession?.noteLinkDropped()
            onDisconnect?(error)
            scheduleReconnect()
        }
    }

    /// Schedules the post-drop reconnect: same peripheral object, the
    /// measured cooldown first.
    @MainActor private func scheduleReconnect() {
        guard autoReconnect, !manuallyDisconnected, !reconnectScheduled else {
            setPhase(.disconnected)
            return
        }
        guard let peripheral, let manager else {
            setPhase(.failed("link dropped with no peripheral to reconnect"))
            return
        }
        reconnectScheduled = true
        setPhase(.reconnecting(after: LinkEtiquette.reconnectCooldown))
        DispatchQueue.main.asyncAfter(deadline: .now() + LinkEtiquette.reconnectCooldown) { [weak self] in
            // Runs on the main queue, the same queue everything here lives
            // on, so no locking is needed.
            MainActor.assumeIsolated {
                guard let self else { return }
                self.reconnectScheduled = false
                guard self.autoReconnect, !self.manuallyDisconnected else { return }
                // Fresh session: hello re-fires from characteristic discovery.
                self.helloSent = false
                self.clockedThisLink = false
                self.setPhase(.connecting)
                manager.connect(peripheral)
            }
        }
    }
}

extension Strap: CBPeripheralDelegate {
    nonisolated public func peripheral(_ p: CBPeripheral, didDiscoverServices error: Error?) {
        MainActor.assumeIsolated {
            guard error == nil else { return }
            if let services = p.services {
                onLog?("services on the strap: \(services.map { Self.channelLabel($0.uuid) }.joined(separator: ", "))")
            }
            if let service = p.services?.first(with: Channel.service) {
                p.discoverCharacteristics(nil, for: service)
            }
            // The live HR stream rides the STANDARD heart-rate service, a
            // separate GATT service on the same peripheral.
            if let hrs = p.services?.first(with: Channel.heartRateService) {
                p.discoverCharacteristics(nil, for: hrs)
            } else {
                onLog?("NO heart-rate service (180D) among the strap's services — live HR has no channel")
            }
        }
    }

    nonisolated public func peripheral(_ p: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        MainActor.assumeIsolated {
            guard error == nil else { return }
            // The standard HR service carries exactly one thing we want: the
            // Heart Rate Measurement notify. Subscribe and stop; the fd4b
            // service below gets its own pass.
            if service.uuid == Channel.heartRateService {
                let found = service.characteristics ?? []
                if found.contains(where: { $0.uuid == Channel.heartRateMeasurement }) {
                    for c in found where c.uuid == Channel.heartRateMeasurement {
                        p.setNotifyValue(true, for: c)
                    }
                    onLog?("subscribing to live HR (2A37) notify")
                } else {
                    onLog?("heart-rate service found but NO 2A37 characteristic in it: \(found.map { Self.channelLabel($0.uuid) }.joined(separator: ", "))")
                }
                return
            }
            for c in service.characteristics ?? [] {
                switch c.uuid {
                case Channel.commandToStrap:
                    if writeChar == nil { writeChar = c }
                case Channel.commandFromStrap, Channel.events,
                     Channel.sensorData, Channel.memoryFault:
                    // The strap talks on ALL FOUR notify characteristics, and a
                    // given frame's channel is not predictable: hello replies
                    // ride commandFromStrap, but live sensor streams, events
                    // and history records can ride any of them. Subscribe to
                    // all four; the parser drops what is not a frame.
                    p.setNotifyValue(true, for: c)
                case Channel.consoleIn:
                    consoleInChar = c
                case Channel.consoleOut:
                    p.setNotifyValue(true, for: c)
                default:
                    break
                }
            }
            sendHelloIfReady()
        }
    }

    nonisolated public func peripheral(_ p: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        MainActor.assumeIsolated {
            // Every notification is also a chance to re-read the bond
            // state: CoreBluetooth gives no dedicated "bond changed"
            // callback, and a bond can complete mid-connection.
            refreshBond()
            guard error == nil, let data = characteristic.value else { return }
            // Live HR samples are NOT frames: the standard 0x2A37 payload is
            // a flags byte + bpm + optional R-R intervals. Parse and publish.
            if characteristic.uuid == Channel.heartRateMeasurement {
                if let (bpm, rr) = HeartRateMeasurement.parse(Array(data)) {
                    onHeartRate?(bpm, rr)
                }
                return
            }
            // The console speaks text, not frames: its notifications go to
            // the console line callback instead of the frame parser.
            if characteristic.uuid == Channel.consoleOut {
                if let lines = Console.textLines(from: Array(data)) {
                    for line in lines { onConsoleLine?(line) }
                }
                return
            }
            // Frames longer than the ATT MTU (247 here) arrive as several
            // notifications: the raw stream's type-0x2B records declare a
            // total near 1.2 KB and span five writes. Buffer per
            // characteristic and emit only complete frames through
            // ``FrameAccumulator``. A lone complete frame still parses
            // through this same path (the buffer holds exactly one frame).
            var acc = fragmentBuffers[characteristic.uuid] ?? FrameAccumulator()
            let frames = acc.consume(data)
            if acc.pending.isEmpty {
                fragmentBuffers[characteristic.uuid] = nil
            } else {
                fragmentBuffers[characteristic.uuid] = acc
            }
            for bytes in frames { ingestFrameBytes(bytes) }

        }
    }

    /// Parse one complete frame's bytes and publish it (hello callback, or
    /// ``onFrame``). Split out of ``peripheral(_:didUpdateValueFor:error:)``
    /// because reassembly now feeds frames here from a buffer. Internal, not
    /// private, so the restored-link hello guard can be tested without a
    /// strap: the byte path is the whole thing it needs.
    func ingestFrameBytes(_ bytes: [UInt8]) {
        MainActor.assumeIsolated {
            guard let frame = Frame(bytes) else {
                // Silently dropped until now: if the raw stream's frames fail a
                // CRC, length or routing check they never reach onFrame, and
                // the app-side tally cannot tell "never arrived" from "arrived
                // but unparseable". Log the first few rejects so the wire says.
                droppedFrames += 1
                if droppedFrames <= 5 {
                    let preview = bytes.prefix(20).map { String($0, radix: 16, uppercase: true) }.joined(separator: " ")
                    onConsoleLine?("gosling: dropped frame #\(droppedFrames) (\(bytes.count) bytes): \(preview)")
                }
                return
            }
            // The hello success is the one frame with a dedicated callback.
            // Everything else, commands, other replies, events, data packets,
            // history events and console logs, lands on onFrame.
            if frame.kind == .response, frame.command == 0x91,
               let response = frame.response, response.result == .success,
               let hello = Hello(response: response) {
                // On a restored link (iOS relaunches onto a still-connected
                // strap) the hello reply can arrive before the command
                // characteristic is discovered. Reporting it then let apps
                // send their handshake into a channel that dropped every
                // write. Ignore it: the client hello sent by
                // sendHelloIfReady() once writeChar is set gets a fresh
                // reply, which then goes through the normal path.
                if writeChar == nil {
                    onLog?("hello arrived before the command channel was ready (restored link); ignoring it, the strap answers the client hello once the channel is up")
                    return
                }
                onHello?(hello)
                // Clock the strap the moment it has identified itself: an
                // un-clocked 5.0 discards sensor data instead of banking
                // it (measured on the test strap). Gated by a flag so an app
                // that wants to control the clock can.
                if claimAutoClock() { setClock() }
            } else {
                historySession?.ingest(frame)
                onFrame?(frame)
            }
        }
    }

    /// Write acknowledgements. A refused acknowledged write is retried
    /// fire-and-forget: the strap sometimes rejects the write-response type
    /// while the link is perfectly fine (measured: the console's memory
    /// read only ever landed this way, and the dogfood phone's hello write
    /// too). The refusal itself surfaces on ``onWriteRefusal`` so an app can
    /// log it.
    nonisolated public func peripheral(_ p: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        MainActor.assumeIsolated {
            if let error {
                onWriteRefusal?(error)
                onLog?("write REFUSED on \(Self.channelLabel(characteristic.uuid)): \(error.localizedDescription)")
            } else {
                onLog?("write acked on \(Self.channelLabel(characteristic.uuid))")
            }
            if !pendingConsoleWrites.isEmpty {
                let payload = pendingConsoleWrites.removeFirst()
                guard let consoleInChar else { return }
                p.writeValue(payload, for: consoleInChar, type: .withoutResponse)
                return
            }
            // A refused command write (hello or any command): retry the same
            // bytes without the write response, which is the type the strap
            // accepts.
            if characteristic.uuid == Channel.commandToStrap, let payload = lastCommandWrite {
                p.writeValue(payload, for: characteristic, type: .withoutResponse)
            }
        }
    }

    /// Descriptor writes: the subscribe step for every notify characteristic
    /// (and the 2A37 live-HR stream). A refused CCCD write means the strap
    /// never started notifying on that channel, so the refusal surfaces on
    /// ``onWriteRefusal`` with the characteristic named — silence on a
    /// subscribed channel then has a candidate cause in the log.
    nonisolated public func peripheral(_ p: CBPeripheral, didWriteValueFor descriptor: CBDescriptor, error: Error?) {
        MainActor.assumeIsolated {
            guard let error else { return }
            let name = descriptor.characteristic.map { Self.channelLabel($0.uuid) } ?? "?"
            onLog?("write refused on \(name)'s descriptor — that channel's notify never started (\(error.localizedDescription))")
            onWriteRefusal?(error)
        }
    }

    /// Notification-state changes: where a subscribe either takes (notify
    /// started) or fails (the strap refused the CCCD write, e.g. needs an
    /// encrypted link). Logged because a silent channel needs a candidate
    /// cause in the log, not a guess.
    nonisolated public func peripheral(_ p: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        MainActor.assumeIsolated {
            let name = Self.channelLabel(characteristic.uuid)
            if let error {
                onLog?("notify state for \(name) failed: \(error.localizedDescription)")
            } else if characteristic.isNotifying {
                onLog?("notify active on \(name)")
            }
        }
    }

    @MainActor private func sendHelloIfReady() {
        guard !helloSent, let writeChar, let peripheral else { return }
        helloSent = true
        lastCommandWrite = Data(Self.clientHello)
        peripheral.writeValue(Data(Self.clientHello), for: writeChar, type: .withResponse)
    }

    /// A short, human name for a characteristic or service UUID, for the
    /// diagnostics on ``onLog``. Full UUID strings get redacted by dogfood
    /// apps' log masking, so labels like "live-hr (2A37)" survive into the
    /// strap log where the raw UUID would not.
    private static func channelLabel(_ uuid: CBUUID) -> String {
        switch uuid.uuidString.uppercased() {
        case "180D": return "hr-service"
        case "2A37": return "live-hr (2A37)"
        case "FD4B0002-CCE1-4033-93CE-002D5875F58A": return "fd4b-cmd-write"
        case "FD4B0003-CCE1-4033-93CE-002D5875F58A": return "fd4b-frames"
        case "FD4B0004-CCE1-4033-93CE-002D5875F58A": return "fd4b-events"
        case "FD4B0005-CCE1-4033-93CE-002D5875F58A": return "fd4b-sensor"
        case "FD4B0007-CCE1-4033-93CE-002D5875F58A": return "fd4b-fault"
        case "FD4B0008-CCE1-4033-93CE-002D5875F58A": return "console-in"
        case "FD4B0009-CCE1-4033-93CE-002D5875F58A": return "console-out"
        default:
            let s = uuid.uuidString.uppercased().replacingOccurrences(of: "-", with: "")
            return "\(s.prefix(4))…\(s.suffix(4))"
        }
    }
}

private extension Array where Element == CBService {
    func first(with uuid: CBUUID) -> CBService? {
        first { $0.uuid == uuid }
    }
}