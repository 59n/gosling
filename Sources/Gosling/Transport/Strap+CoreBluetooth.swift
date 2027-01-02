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
            // adopt the peripheral here; radioFind() reattaches or
            // reconnects it once Bluetooth is on.
            p.delegate = self
            wantedPeripheral = p
            setPhase(.connecting)
        }
    }

    /// Bluetooth turned on (or changed state). CoreBluetooth calls this; an app never does.
    ///
    /// Reports the state on ``onPowerChange``. Once Bluetooth is on and
    /// ``connect(to:)`` has named a strap, Gosling reattaches a restored link,
    /// connects a strap iOS already knows, or scans for it as a last resort.
    /// Any other state ends a live link (`PowerPlan`).
    nonisolated public func centralManagerDidUpdateState(_ central: CBCentralManager) {
        let state = central.state
        MainActor.assumeIsolated { bluetoothChanged(to: state) }
    }

    /// A scan found a strap. CoreBluetooth calls this; an app never does.
    ///
    /// Gosling only scans when iOS has no cached record of the wanted strap.
    /// It connects the first match and stops scanning.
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
            issueConnect()
        }
    }

    /// The link came up. CoreBluetooth calls this; an app never does.
    ///
    /// Gosling starts from clean per-link state and discovers every service, so
    /// the standard heart rate and battery services are found next to the
    /// strap's own.
    nonisolated public func centralManager(_ central: CBCentralManager, didConnect p: CBPeripheral) {
        MainActor.assumeIsolated {
            guard isCurrent(p) else { return }
            peripheral = p
            connectedIdentifier = p.identifier.uuidString
            linkCameUp(restored: false)
        }
    }

    /// A connect attempt failed. CoreBluetooth calls this; an app never does.
    ///
    /// A failed attempt is a drop like any other: ``onDisconnect`` fires with
    /// the error and, when ``autoReconnect`` is on and nothing else is
    /// already scheduling a reconnect, the retry goes out after the measured
    /// cooldown (`ReconnectPolicy/retriesFailedConnect`). Only when no
    /// retry is due does the phase become ``ConnectionPhase/failed(_:)``.
    nonisolated public func centralManager(_ central: CBCentralManager, didFailToConnect p: CBPeripheral, error: Error?) {
        MainActor.assumeIsolated {
            guard isCurrent(p) else { return }
            connectFailed(error)
        }
    }

    /// The link dropped. CoreBluetooth calls this; an app never does.
    ///
    /// Gosling clears the per-link state and, when ``autoReconnect`` is on,
    /// reconnects: at once if the link had been up for at least
    /// ``LinkEtiquette/reconnectCooldown``, otherwise after that cooldown.
    nonisolated public func centralManager(_ central: CBCentralManager, didDisconnectPeripheral p: CBPeripheral, error: Error?) {
        MainActor.assumeIsolated {
            guard isCurrent(p) else { return }
            linkDropped(error)
        }
    }
}

extension Strap: CBPeripheralDelegate {
    /// Whether a callback is about the strap this connection is for now, and
    /// not a late one about an earlier peripheral.
    private func isCurrent(_ p: CBPeripheral) -> Bool {
        p.identifier == (peripheral ?? wantedPeripheral)?.identifier
    }

    /// The strap's services were discovered. CoreBluetooth calls this; an app never does.
    nonisolated public func peripheral(_ p: CBPeripheral, didDiscoverServices error: Error?) {
        MainActor.assumeIsolated {
            guard isCurrent(p) else { return }
            if let error {
                strapServiceUnusable("service discovery failed: \(error.localizedDescription)")
                return
            }
            if let services = p.services {
                guard log("services on the strap: \(services.map { Self.channelLabel($0.uuid) }.joined(separator: ", "))") else { return }
            }
            let strapService = p.services?.first(with: Channel.service)
            if let strapService { p.discoverCharacteristics(nil, for: strapService) }
            // The live HR stream rides the STANDARD heart-rate service, a
            // separate GATT service on the same peripheral.
            if let hrs = p.services?.first(with: Channel.heartRateService) {
                p.discoverCharacteristics(nil, for: hrs)
            } else {
                guard log("NO heart-rate service (180D) among the strap's services: live HR has no channel") else { return }
            }
            // The standard Device Information service carries what the strap
            // SAYS it is. Only the five fields we want get discovered; the
            // reads fire in didDiscoverCharacteristicsFor.
            if let dis = p.services?.first(with: Channel.deviceInformationService) {
                p.discoverCharacteristics(
                    [Channel.modelNumber, Channel.serialNumber, Channel.firmwareRevision,
                     Channel.hardwareRevision, Channel.manufacturerName],
                    for: dis)
            } else {
                guard log("NO device information service (180A) among the strap's services: the model falls back to the hello") else { return }
            }
            // The standard Battery service carries the live state of charge.
            // Its one characteristic (Battery Level, 0x2A19) gets discovered;
            // the subscribe and read fire in didDiscoverCharacteristicsFor.
            if let batt = p.services?.first(with: Channel.batteryService) {
                p.discoverCharacteristics([Channel.batteryLevel], for: batt)
            } else {
                guard log("NO battery service (180F) among the strap's services: the battery figure comes only from the hello") else { return }
            }
            // Last, because it calls out to the app.
            if strapService == nil { strapServiceUnusable("the strap's own service is missing") }
        }
    }

    /// A service's characteristics were discovered. CoreBluetooth calls this; an app never does.
    ///
    /// Gosling subscribes to every notify characteristic, reads the device
    /// information and battery values, and sends the hello once the command
    /// characteristic is ready.
    nonisolated public func peripheral(_ p: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        MainActor.assumeIsolated {
            guard isCurrent(p) else { return }
            if let error {
                let reason = "characteristic discovery failed: \(error.localizedDescription)"
                if service.uuid == Channel.service {
                    strapServiceUnusable(reason)
                } else {
                    onLog?("\(Self.channelLabel(service.uuid)): \(reason)")
                }
                return
            }
            // The standard HR service carries exactly one thing we want: the
            // Heart Rate Measurement notify. Subscribe and stop; the fd4b
            // service below gets its own pass.
            if service.uuid == Channel.heartRateService {
                let found = service.characteristics ?? []
                if found.contains(where: { $0.uuid == Channel.heartRateMeasurement }) {
                    for c in found where c.uuid == Channel.heartRateMeasurement {
                        heartRateChar = c
                        applyHeartRateWish()
                    }
                } else {
                    onLog?("heart-rate service found but NO 2A37 characteristic in it: \(found.map { Self.channelLabel($0.uuid) }.joined(separator: ", "))")
                }
                return
            }
            // The Device Information service carries plain reads, not
            // notifies: each of the five fields is a readValue, and the
            // values arrive in didUpdateValueFor like every other read.
            if service.uuid == Channel.deviceInformationService {
                let wanted: Set<CBUUID> = [Channel.modelNumber, Channel.serialNumber,
                                           Channel.firmwareRevision, Channel.hardwareRevision,
                                           Channel.manufacturerName]
                for c in service.characteristics ?? [] where wanted.contains(c.uuid) {
                    p.readValue(for: c)
                }
                return
            }
            // The Battery service carries one characteristic we want:
            // Battery Level (0x2A19). Subscribe for live updates AND read
            // once now; the value arrives in didUpdateValueFor.
            if service.uuid == Channel.batteryService {
                for c in service.characteristics ?? [] where c.uuid == Channel.batteryLevel {
                    guard subscribe(c, on: p) else { return }
                    p.readValue(for: c)
                }
                return
            }
            for c in service.characteristics ?? [] {
                switch c.uuid {
                case Channel.commandToStrap:
                    if writeChar == nil { writeChar = c }
                case Channel.commandFromStrap, Channel.events,
                     Channel.sensorData, Channel.memoryFault:
                    // Replies come on commandFromStrap, history and live streams
                    // on sensorData, events on both events and sensorData. The
                    // parser goes by the frame's type all the same, never by
                    // the characteristic.
                    guard subscribe(c, on: p) else { return }
                case Channel.consoleOut:
                    guard subscribe(c, on: p) else { return }
                default:
                    break
                }
            }
            guard writeChar != nil else {
                strapServiceUnusable("the strap's command characteristic is missing")
                return
            }
            sendHelloIfReady()
        }
    }

    /// A notification or read arrived. CoreBluetooth calls this; an app never does.
    ///
    /// What comes on the strap's reply, event and sensor data characteristics
    /// goes through a ``FrameAccumulator`` and out as whole frames. The
    /// standard services and the console text are decoded directly, and the
    /// diagnostics characteristic is left out.
    nonisolated public func peripheral(_ p: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        MainActor.assumeIsolated {
            // Every notification is also a chance to re-read the bond
            // state: CoreBluetooth gives no dedicated "bond changed"
            // callback, and a bond can complete mid-connection.
            guard isCurrent(p) else { return }
            let generation = connectionGeneration
            refreshBond()
            guard generation == connectionGeneration else { return }
            guard error == nil, let data = characteristic.value else { return }
            // Live HR samples are NOT frames: the standard 0x2A37 payload is
            // a flags byte + bpm + optional R-R intervals. Parse and publish.
            if characteristic.uuid == Channel.heartRateMeasurement {
                if let (bpm, rr) = HeartRateMeasurement.parse(Array(data)) {
                    onHeartRate?(bpm, rr)
                }
                return
            }
            // The DIS values are plain reads of the standard Device
            // Information service, not frames and not notifies: decode the
            // text into the per-link DeviceInfo and publish it.
            if characteristic.uuid == Channel.modelNumber
                || characteristic.uuid == Channel.serialNumber
                || characteristic.uuid == Channel.firmwareRevision
                || characteristic.uuid == Channel.hardwareRevision
                || characteristic.uuid == Channel.manufacturerName {
                ingestDeviceInfo(characteristic.uuid, data)
                return
            }
            // Battery Level is a plain standard read/notify, not a frame:
            // one byte, 0 to 100 percent. Parse and publish when it decodes.
            if characteristic.uuid == Channel.batteryLevel {
                if let percent = BatteryLevel.percent(from: Array(data)) {
                    batteryLevel = percent
                    onBatteryLevel?(percent)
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
            ingestNotification(data, on: characteristic.uuid)
        }
    }

    /// Adds one notification to its characteristic's buffer and passes on
    /// what came out, damaged bytes included.
    func ingestNotification(_ data: some Sequence<UInt8>, on channel: CBUUID) {
        // Diagnostics are not frames (1,648 notifications in our captures, none
        // of them a frame). In the parser they would count as damage and refuse
        // healthy history bursts.
        guard channel != Channel.memoryFault else { return }
        var buffer = fragmentBuffers[channel] ?? FrameAccumulator()
        let pieces = buffer.receive(data)
        fragmentBuffers[channel] = buffer.pending.isEmpty ? nil : buffer
        passOn(pieces, on: channel, to: historySession)
    }

    /// Passes on several pieces that arrived together, to the session that was
    /// open when they did: one started meanwhile, from a callback, has nothing
    /// to do with them. Stops when the app gives up the link in a callback.
    private func passOn(_ pieces: [FrameAccumulator.Piece], on channel: CBUUID, to session: HistorySync?) {
        let generation = connectionGeneration
        for piece in pieces {
            passOn(piece.bytes, on: channel, to: session)
            guard generation == connectionGeneration else { return }
        }
    }

    /// Stops waiting for the rest of half-received history frames and passes on
    /// what their buffers hold.
    ///
    /// A buffer with only the first part of another frame (a live sample, say)
    /// is left alone, because the rest of that is still on its way. So is one
    /// that holds too little to tell (`FrameAccumulator.Remainder`).
    ///
    /// - Parameters:
    ///   - except: a characteristic to leave alone.
    ///   - session: the session that hears about it, nil for none.
    func flushFragmentBuffers(except: CBUUID? = nil, to session: HistorySync?) {
        for channel in Array(fragmentBuffers.keys) where channel != except {
            guard var buffer = fragmentBuffers[channel], buffer.remainder == .mayHoldHistory else { continue }
            fragmentBuffers[channel] = nil
            passOn(buffer.flush(), on: channel, to: session)
        }
    }

    /// Settles the other buffers before a history marker is acted on.
    private func settleBuffers(before marker: HistoryEvent, on channel: CBUUID?, for session: HistorySync) {
        if marker.meta == .start {
            // Whatever the buffers hold at the first START is older than this
            // download. Half a record of an earlier one would otherwise count
            // as a loss at the first END.
            if session.awaitsFirstBurst {
                flushFragmentBuffers(except: channel, to: nil)
                _ = freshDoubt(except: channel)
            }
            return
        }
        // At the end of a burst everything the strap sent before it has
        // arrived, so half a record in another buffer has lost its rest. The
        // session must know before it decides on the ack. This
        // characteristic's own buffer only holds later bytes.
        flushFragmentBuffers(except: channel, to: session)
        if freshDoubt(except: channel) { session.takeDoubt() }
    }

    /// Whether another buffer holds bytes that may be the start of a record.
    /// The same bytes count once: a stray tail that never grows would refuse
    /// every burst from then on.
    private func freshDoubt(except channel: CBUUID?) -> Bool {
        var found = false
        for key in Array(fragmentBuffers.keys) where key != channel {
            if fragmentBuffers[key]?.takeDoubt() == true { found = true }
        }
        return found
    }

    /// Parse one complete frame's bytes and publish it (hello callback, or
    /// ``onFrame``). Damaged bytes come through here too and fail the parse.
    /// Split out of ``peripheral(_:didUpdateValueFor:error:)`` because
    /// reassembly now feeds frames here from a buffer. Internal, not
    /// private, so the restored-link hello guard can be tested without a
    /// strap: the byte path is the whole thing it needs.
    func ingestFrameBytes(_ bytes: [UInt8], on channel: CBUUID? = nil) {
        passOn(bytes, on: channel, to: historySession)
    }

    private func passOn(_ bytes: [UInt8], on channel: CBUUID?, to session: HistorySync?) {
        MainActor.assumeIsolated {
            let generation = connectionGeneration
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
                // The open history session hears about the damaged bytes: the
                // kind of a damaged frame cannot be trusted, so any damaged
                // frame marks its burst damaged and the ack is refused,
                // keeping the records on the strap (see
                // `HistorySync.takeDamage(_:)`). A frame whose checksums
                // hold is only of a type Gosling does not know: nothing was
                // lost.
                if !Frame.checksumsHold(bytes) {
                    session?.takeDamage(bytes)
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
                if !radio.radioCanWrite {
                    onLog?("hello arrived before the command channel was ready (restored link); ignoring it, the strap answers the client hello once the channel is up")
                    return
                }
                guard helloAnswered() else {
                    onLog?("one more answer to a hello that was sent again; not reported twice")
                    return
                }
                // Clock the strap the moment it has identified itself: an
                // un-clocked 5.0 discards sensor data instead of banking
                // it (measured on the test strap). Before onHello, because an
                // app may start a history sync there and SET_CLOCK in the
                // middle of one stops its data. Gated by a flag so an app
                // that wants to control the clock can.
                if claimAutoClock() {
                    if historySession == nil {
                        setClock()
                        guard generation == connectionGeneration else { return }
                    } else {
                        // Started before this answer came: the clock waits
                        // until it is over (``sendHeldClock()``).
                        clockHeld = true
                    }
                }
                onHello?(hello)
            } else {
                if let session, let marker = frame.historyEvent {
                    settleBuffers(before: marker, on: channel, for: session)
                }
                if frame.kind == .response, frame.command == 0x91, let result = frame.response?.result {
                    switch result {
                    case .success:
                        // Answered, only not in a form Gosling can read: asking
                        // again would bring the same.
                        _ = helloAnswered()
                        onLog?("a hello reply Gosling cannot read")
                    case .failure, .unsupported:
                        helloRefused()
                    case .pending:
                        break // the real answer follows
                    }
                }
                session?.take(frame)
                // The app may have given up the link in one of those callbacks.
                guard generation == connectionGeneration else { return }
                onFrame?(frame)
            }
        }
    }

    /// Write acknowledgements. A refused acknowledged write is retried
    /// fire-and-forget, before the next command goes out, and only the refused
    /// one: accepted writes are never sent again (issue #3). The strap
    /// sometimes rejects the write-response type while the link is perfectly
    /// fine (measured: the dogfood phone's hello write). The refusal itself
    /// surfaces on ``onWriteRefusal`` so an app can log it.
    nonisolated public func peripheral(_ p: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        MainActor.assumeIsolated {
            // The only characteristic Gosling writes to.
            guard isCurrent(p), characteristic.uuid == Channel.commandToStrap else { return }
            commandWriteAnswered(error)
        }
    }

    /// Notification-state changes: where a subscribe either takes (notify
    /// started) or fails (the strap refused it, e.g. needs an encrypted
    /// link). A refusal on the strap's own service surfaces on
    /// ``onLinkProblem``.
    nonisolated public func peripheral(_ p: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        MainActor.assumeIsolated {
            guard isCurrent(p) else { return }
            subscriptionAnswered(characteristic.uuid, isNotifying: characteristic.isNotifying, error: error)
        }
    }

    /// Brings the live heart-rate subscription in line with
    /// ``Strap/wantsHeartRate``. Does nothing without a link; the discovery
    /// pass calls it again on the next one.
    @MainActor func applyHeartRateWish() {
        let plan = HeartRatePlan.action(wanted: wantsHeartRate,
                                        linkUp: peripheral?.state == .connected,
                                        hasCharacteristic: heartRateChar != nil)
        guard plan != .leave, let peripheral, let heartRateChar else { return }
        if plan == .subscribe {
            guard log("subscribing to live HR (2A37) notify") else { return }
            subscribe(heartRateChar, on: peripheral)
        } else {
            // Written even when it does not report notifying: a restored link can claim either.
            guard log("live HR (2A37) off: not wanted now") else { return }
            peripheral.setNotifyValue(false, for: heartRateChar)
        }
    }

    /// Subscribes one characteristic for notifications, applying
    /// ``NotifyPlan/notifyWrites(isNotifying:restoredLink:)``: normally a
    /// single `setNotifyValue(true)`, but on a restored link whose
    /// characteristic already reports notifying, an off-then-on cycle first
    /// (the restored subscription can be stale: it claims notifying yet
    /// delivers nothing, and a plain re-subscribe on it is a no-op).
    ///
    /// - Returns: false when the app took the connection over in ``onLog``.
    @discardableResult
    @MainActor private func subscribe(_ c: CBCharacteristic, on p: CBPeripheral) -> Bool {
        let writes = NotifyPlan.notifyWrites(isNotifying: c.isNotifying, restoredLink: restoredLink)
        if writes.count > 1 {
            guard log("re-subscribing \(Self.channelLabel(c.uuid)) after restore") else { return false }
        }
        for value in writes {
            p.setNotifyValue(value, for: c)
        }
        return true
    }

    /// Stores one Device Information field into the per-link ``Strap/deviceInfo``
    /// and fires ``Strap/onDeviceInfo``. Called from the value delegate for
    /// each of the five DIS characteristics whose read just landed.
    @MainActor private func ingestDeviceInfo(_ uuid: CBUUID, _ data: Data) {
        let text = Self.deviceInfoText(from: data)
        switch uuid {
        case Channel.modelNumber:
            deviceInfo?.modelNumber = text
            if let text { onLog?("device info: model number = \(text)") }
        case Channel.serialNumber:
            deviceInfo?.serialNumber = text
            // The serial is a personal-ish identifier: the log carries only
            // its model-deciding prefix, not the whole thing.
            if let text { onLog?("device info: serial = \(text.prefix(3))…") }
        case Channel.firmwareRevision:
            deviceInfo?.firmwareRevision = text
            if let text { onLog?("device info: firmware revision = \(text)") }
        case Channel.hardwareRevision:
            deviceInfo?.hardwareRevision = text
            if let text { onLog?("device info: hardware revision = \(text)") }
        case Channel.manufacturerName:
            deviceInfo?.manufacturerName = text
            if let text { onLog?("device info: manufacturer name = \(text)") }
        default:
            break
        }
        if let deviceInfo { onDeviceInfo?(deviceInfo) }
    }

    /// Decodes one Device Information value: UTF-8 text with NUL padding
    /// and surrounding whitespace trimmed away (the standard characteristics
    /// are UTF-8 LE, and straps pad them with NULs). nil when nothing
    /// readable is left.
    private static func deviceInfoText(from data: Data) -> String? {
        let text = String(decoding: data, as: UTF8.self)
            .replacingOccurrences(of: "\u{0}", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    /// A short, human name for a characteristic or service UUID, for the
    /// diagnostics on ``onLog``. Full UUID strings get redacted by dogfood
    /// apps' log masking, so labels like "live-hr (2A37)" survive into the
    /// strap log where the raw UUID would not.
    static func channelLabel(_ uuid: CBUUID) -> String {
        switch uuid.uuidString.uppercased() {
        case "180D": return "hr-service"
        case "2A37": return "live-hr (2A37)"
        case "180A": return "dis-service"
        case "180F": return "battery-service"
        case "2A19": return "battery-level (2A19)"
        case "2A24": return "model-number (2A24)"
        case "2A25": return "serial-number (2A25)"
        case "2A26": return "firmware-revision (2A26)"
        case "2A27": return "hardware-revision (2A27)"
        case "2A29": return "manufacturer-name (2A29)"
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