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
        clearLinkReceiveState()
        linkUpAt = Date()
        // The subscriptions iOS restored can be stale (claiming notifying
        // while delivering nothing), so this link's subscription pass runs
        // the off-then-on cycle (NotifyPlan).
        restoredLink = true
        deviceInfo = DeviceInfo()   // fresh DIS reading for this link
        batteryLevel = nil          // fresh battery for this link
        setPhase(.connected)
        refreshBond()
        p.discoverServices(nil)
    }

    /// Bluetooth turned on (or changed state). CoreBluetooth calls this; an app never does.
    ///
    /// Once Bluetooth is on and ``connect(to:)`` has named a strap, Gosling
    /// reattaches a restored link, connects a strap iOS already knows, or
    /// scans for it as a last resort.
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
                case .adoptReconnect:
                    central.connect(adopted)
                    markConnectIssued()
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
                markConnectIssued()
            } else {
                central.scanForPeripherals(withServices: [Channel.service],
                                           options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
            }
        }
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
            central.connect(peripheral)
            markConnectIssued()
        }
    }

    /// The link came up. CoreBluetooth calls this; an app never does.
    ///
    /// Gosling resets the per-link state (device info, battery, bond) and
    /// discovers every service, so the standard heart rate and battery
    /// services are found next to the strap's own. The link answering also
    /// clears any watchdog cancel still in flight (`clearConnectWatchdog`).
    nonisolated public func centralManager(_ central: CBCentralManager, didConnect p: CBPeripheral) {
        MainActor.assumeIsolated {
            clearConnectWatchdog()
            peripheral = p
            connectedIdentifier = p.identifier.uuidString
            linkUpAt = Date()
            restoredLink = false    // a fresh connect, not a restoration
            deviceInfo = DeviceInfo()   // fresh DIS reading for this link
            batteryLevel = nil          // fresh battery for this link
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

    /// A connect attempt failed. CoreBluetooth calls this; an app never does.
    ///
    /// A failed attempt is a drop like any other: ``onDisconnect`` fires with
    /// the error and, when ``autoReconnect`` is on and nothing else is
    /// already scheduling a reconnect, the retry goes out after the measured
    /// cooldown (`ReconnectPolicy/retriesFailedConnect`). Only when no
    /// retry is due does the phase become ``ConnectionPhase/failed(_:)``.
    nonisolated public func centralManager(_ central: CBCentralManager, didFailToConnect p: CBPeripheral, error: Error?) {
        MainActor.assumeIsolated {
            // The stuck-connect watchdog cancels its own pending attempt, and
            // CoreBluetooth answers that cancel with a failed-connect callback.
            // It is our cancel, not a strap failure: the watchdog already
            // re-issued a pending connect, so consume the flag once and
            // re-issue again (the first connect may have raced the cancel)
            // instead of logging a drop that never happened. Guarded on no
            // link having come up, so a genuine failure after a link came
            // up still goes through the normal retry path below.
            if ReconnectPolicy.isOurWatchdogCancel(cancelInFlight: watchdogCancelInFlight,
                                                    linkUp: linkUpAt != nil) {
                watchdogCancelInFlight = false
                reissueConnectAfterWatchdogCancel()
                return
            }
            clearConnectWatchdog()
            let message = error?.localizedDescription ?? "connect failed"
            onDisconnect?(error)
            guard ReconnectPolicy.retriesFailedConnect(
                autoReconnect: autoReconnect,
                manuallyDisconnected: manuallyDisconnected,
                reconnectScheduled: reconnectScheduled,
                hasTarget: (peripheral ?? wantedPeripheral) != nil
            ) else {
                setPhase(.failed(message))
                return
            }
            // No link ever came up, so there is no lifetime to measure: the
            // policy waits the cooldown before the next attempt.
            onLog?("connect attempt failed (\(message)) — retrying after the cooldown")
            scheduleReconnect()
        }
    }

    /// The link dropped. CoreBluetooth calls this; an app never does.
    ///
    /// Gosling clears the per-link state and, when ``autoReconnect`` is on,
    /// reconnects: at once if the link had been up for at least
    /// ``LinkEtiquette/reconnectCooldown``, otherwise after that cooldown.
    nonisolated public func centralManager(_ central: CBCentralManager, didDisconnectPeripheral p: CBPeripheral, error: Error?) {
        MainActor.assumeIsolated {
            // The watchdog's cancel can also answer as a disconnect. As with
            // `didFailToConnect`, consume the flag once and re-issue instead
            // of reporting a drop that never happened; a link that came up
            // falls through to the normal drop handling below.
            if ReconnectPolicy.isOurWatchdogCancel(cancelInFlight: watchdogCancelInFlight,
                                                    linkUp: linkUpAt != nil) {
                watchdogCancelInFlight = false
                reissueConnectAfterWatchdogCancel()
                return
            }
            clearConnectWatchdog()
            clearLinkReceiveState()
            // How long the dropped link was up, so the reconnect policy can
            // tell a fast-cycle drop (wait the cooldown) from a settled one
            // (connect at once, it survives suspension).
            let lifetime = linkUpAt.map { Date().timeIntervalSince($0) }
            linkUpAt = nil
            restoredLink = false
            deviceInfo = nil
            batteryLevel = nil
            historySession?.noteLinkDropped()
            onDisconnect?(error)
            scheduleReconnect(linkLifetime: lifetime)
        }
    }

    /// Schedules the post-drop reconnect: same peripheral object. A link
    /// that was up at least the measured cooldown reconnects immediately
    /// with a pending connect (no timeout, survives app suspension); a
    /// short-lived link (or one that never came up) waits the cooldown
    /// first. See `ReconnectPolicy`.
    ///
    /// The target is the connected peripheral when there is one, else the
    /// wanted one: a connect that FAILED never set ``peripheral``, so a
    /// first-connect retry (``didFailToConnect``) leans on
    /// ``wantedPeripheral``, which every connect path sets before issuing
    /// the connect.
    @MainActor private func scheduleReconnect(linkLifetime: TimeInterval? = nil) {
        guard autoReconnect, !manuallyDisconnected, !reconnectScheduled else {
            setPhase(.disconnected)
            return
        }
        guard let target = peripheral ?? wantedPeripheral, let manager else {
            setPhase(.failed("link dropped with no peripheral to reconnect"))
            return
        }
        switch ReconnectPolicy.step(linkLifetime: linkLifetime) {
        case .connectNow:
            reconnectScheduled = false
            // Fresh session: hello re-fires from characteristic discovery.
            helloSent = false
            commandWrites.reset()
            clockedThisLink = false
            setPhase(.connecting)
            manager.connect(target)
            markConnectIssued()
            if let lifetime = linkLifetime {
                onLog?("link dropped after \(Int(lifetime))s up: connect left pending, it completes when the strap is back")
            }
        case .connectAfter(let wait):
            reconnectScheduled = true
            // The generation this reconnect was scheduled at: a disconnect()
            // bumps it, and the closure below must not act on the fresh
            // connection connect(to:) then builds (it would reconnect the
            // old target onto the new manager).
            let generation = connectionGeneration
            setPhase(.reconnecting(after: wait))
            DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
                // Runs on the main queue, the same queue everything here lives
                // on, so no locking is needed.
                MainActor.assumeIsolated {
                    guard let self else { return }
                    guard ReconnectPolicy.delayedReconnectMayAct(scheduledGeneration: generation,
                                                                 currentGeneration: self.connectionGeneration) else {
                        return
                    }
                    self.reconnectScheduled = false
                    guard self.autoReconnect, !self.manuallyDisconnected else { return }
                    // Fresh session: hello re-fires from characteristic discovery.
                    self.helloSent = false
                    self.commandWrites.reset()
                    self.clockedThisLink = false
                    self.setPhase(.connecting)
                    manager.connect(target)
                    self.markConnectIssued()
                }
            }
        }
    }
}

// MARK: - Stuck-connect watchdog

extension Strap {
    /// Marks a connect attempt issued and (re)arms the stuck-connect
    /// watchdog. Every path that calls CoreBluetooth's `connect` goes
    /// through here (the delegate callbacks and ``scheduleReconnect``
    /// above); the watchdog fires only while the phase is still
    /// connecting, cancels the pending attempt and re-issues a fresh
    /// pending connect at once (see ``connectWatchdogFired``). A pending
    /// connect has no timeout on iOS (that is what an overnight background
    /// link needs), but an attempt stuck in a broken handshake held a field
    /// phone link dead for 2 h 20 min (measured 21 Dec 2026) while the
    /// strap banked five hours of records. Note this clears
    /// `watchdogCancelInFlight`: a re-issue sets the flag only after this
    /// call returns.
    @MainActor func markConnectIssued() {
        connectIssuedAt = Date()
        watchdogCancelInFlight = false
        connectWatchdog?.invalidate()
        connectWatchdog = nil
        let timeout = connectStallTimeout
        guard timeout > 0 else { return }
        connectWatchdog = Timer.scheduledTimer(withTimeInterval: timeout, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.connectWatchdogFired() }
        }
    }

    /// Ends the watchdog: the attempt answered, failed, dropped or was
    /// cancelled by the caller. Safe to call at any time.
    @MainActor func clearConnectWatchdog() {
        connectIssuedAt = nil
        connectWatchdog?.invalidate()
        connectWatchdog = nil
        watchdogCancelInFlight = false
    }

    /// The watchdog fired: a connect attempt has been pending
    /// ``connectStallTimeout`` with no answer. Cancel it and, in the same
    /// turn, issue a fresh pending connect, never a cooldown wait, which
    /// would leave nothing pending for iOS to wake the app on if it
    /// suspended in the interval. With no manager or target there is
    /// nothing to cancel or re-issue, so the handover keeps the old
    /// `scheduleReconnect` result.
    @MainActor private func connectWatchdogFired() {
        connectWatchdog = nil
        guard let issuedAt = connectIssuedAt,
              ReconnectPolicy.connectStalled(pendingFor: Date().timeIntervalSince(issuedAt),
                                             timeout: connectStallTimeout)
        else { return }
        connectIssuedAt = nil
        onLog?("connect pending \(Int(Date().timeIntervalSince(issuedAt)))s with no answer; cancelling the attempt and re-issuing it at once")
        guard let target = peripheral ?? wantedPeripheral, let manager else {
            scheduleReconnect()
            return
        }
        watchdogCancelInFlight = true
        manager.cancelPeripheralConnection(target)
        reissueConnectAfterWatchdogCancel()
        // One use: set here and never by the re-issue itself, so only the first
        // answer after a cancel skips the cooldown. Set by the re-issue, every
        // genuine failure after it would reconnect at once, without end.
        watchdogCancelInFlight = phase == .connecting
    }

    /// Re-issue the connect after a watchdog cancel, resetting the
    /// per-session state exactly as the `.connectNow` arm of
    /// ``scheduleReconnect`` does, and re-arming the watchdog. Leaves the
    /// cancel flag cleared (``markConnectIssued`` clears it);
    /// ``connectWatchdogFired`` sets it after this returns. The cooldown guards for
    /// real drops and genuine failed connects are untouched: those still
    /// go through ``scheduleReconnect``.
    @MainActor private func reissueConnectAfterWatchdogCancel() {
        guard let target = peripheral ?? wantedPeripheral, let manager else {
            watchdogCancelInFlight = false
            setPhase(.failed("link dropped with no peripheral to reconnect"))
            return
        }
        guard autoReconnect, !manuallyDisconnected, !reconnectScheduled else {
            watchdogCancelInFlight = false
            setPhase(.disconnected)
            return
        }
        reconnectScheduled = false
        helloSent = false
        commandWrites.reset()
        clockedThisLink = false
        setPhase(.connecting)
        manager.connect(target)
        markConnectIssued()
    }
}

extension Strap: CBPeripheralDelegate {
    /// The strap's services were discovered. CoreBluetooth calls this; an app never does.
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
            // The standard Device Information service carries what the strap
            // SAYS it is. Only the five fields we want get discovered; the
            // reads fire in didDiscoverCharacteristicsFor.
            if let dis = p.services?.first(with: Channel.deviceInformationService) {
                p.discoverCharacteristics(
                    [Channel.modelNumber, Channel.serialNumber, Channel.firmwareRevision,
                     Channel.hardwareRevision, Channel.manufacturerName],
                    for: dis)
            } else {
                onLog?("NO device information service (180A) among the strap's services — the model falls back to the hello")
            }
            // The standard Battery service carries the live state of charge.
            // Its one characteristic (Battery Level, 0x2A19) gets discovered;
            // the subscribe and read fire in didDiscoverCharacteristicsFor.
            if let batt = p.services?.first(with: Channel.batteryService) {
                p.discoverCharacteristics([Channel.batteryLevel], for: batt)
            } else {
                onLog?("NO battery service (180F) among the strap's services — the battery figure comes only from the hello")
            }
        }
    }

    /// A service's characteristics were discovered. CoreBluetooth calls this; an app never does.
    ///
    /// Gosling subscribes to every notify characteristic, reads the device
    /// information and battery values, and sends the hello once the command
    /// characteristic is ready.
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
                    subscribe(c, on: p)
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
                    // The strap talks on ALL FOUR notify characteristics, and a
                    // given frame's channel is not predictable: hello replies
                    // ride commandFromStrap, but live sensor streams, events
                    // and history records can ride any of them. Subscribe to
                    // all four; the parser drops what is not a frame.
                    subscribe(c, on: p)
                case Channel.consoleIn:
                    consoleInChar = c
                case Channel.consoleOut:
                    subscribe(c, on: p)
                default:
                    break
                }
            }
            sendHelloIfReady()
        }
    }

    /// A notification or read arrived. CoreBluetooth calls this; an app never does.
    ///
    /// Standard heart rate and battery values are decoded directly; every
    /// other notification goes through a ``FrameAccumulator`` and out as
    /// whole frames.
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
                // The open history session hears about the damaged bytes: the
                // kind of a damaged frame cannot be trusted, so any damaged
                // frame inside a burst marks that burst damaged and its ack is
                // refused, keeping the records on the strap (see
                // `HistorySync.noteDamagedFrame(_:)`). Outside a burst the
                // session ignores them. A frame whose checksums hold is only
                // of a type Gosling does not know: nothing was lost.
                if !Frame.checksumsHold(bytes) {
                    historySession?.noteDamagedFrame(bytes)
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
    /// fire-and-forget, and only the refused one: accepted writes are never
    /// sent again (issue #3). The strap sometimes rejects the write-response
    /// type while the link is perfectly fine (measured: the console's memory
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
            // Consumed first, on every command-channel callback, so the queue stays
            // in step even while console writes are waiting below.
            // A refused command write (hello or any command) is retried once,
            // fire-and-forget, with the write-response-free type the strap
            // accepts; an accepted write is never sent again (issue #3: the
            // retry used to re-send the last command on EVERY callback).
            if characteristic.uuid == Channel.commandToStrap,
               let retry = commandWrites.completed(refused: error != nil) {
                p.writeValue(retry, for: characteristic, type: .withoutResponse)
            }
            if !pendingConsoleWrites.isEmpty {
                let payload = pendingConsoleWrites.removeFirst()
                guard let consoleInChar else { return }
                p.writeValue(payload, for: consoleInChar, type: .withoutResponse)
                return
            }
        }
    }

    /// Descriptor writes: the subscribe step for every notify characteristic
    /// (and the 2A37 live-HR stream). A refused CCCD write means the strap
    /// never started notifying on that channel, so the refusal surfaces on
    /// ``onWriteRefusal`` with the characteristic named, so silence on a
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
        commandWrites.sent(Data(Self.clientHello))
        peripheral.writeValue(Data(Self.clientHello), for: writeChar, type: .withResponse)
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
            onLog?("subscribing to live HR (2A37) notify")
            subscribe(heartRateChar, on: peripheral)
        } else {
            // Written even when it does not report notifying: a restored link can claim either.
            onLog?("live HR (2A37) off: not wanted now")
            peripheral.setNotifyValue(false, for: heartRateChar)
        }
    }

    /// Subscribes one characteristic for notifications, applying
    /// ``NotifyPlan/notifyWrites(isNotifying:restoredLink:)``: normally a
    /// single `setNotifyValue(true)`, but on a restored link whose
    /// characteristic already reports notifying, an off-then-on cycle first
    /// (the restored subscription can be stale: it claims notifying yet
    /// delivers nothing, and a plain re-subscribe on it is a no-op).
    @MainActor private func subscribe(_ c: CBCharacteristic, on p: CBPeripheral) {
        let writes = NotifyPlan.notifyWrites(isNotifying: c.isNotifying, restoredLink: restoredLink)
        if writes.count > 1 {
            onLog?("re-subscribing \(Self.channelLabel(c.uuid)) after restore")
        }
        for value in writes {
            p.setNotifyValue(value, for: c)
        }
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
    private static func channelLabel(_ uuid: CBUUID) -> String {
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