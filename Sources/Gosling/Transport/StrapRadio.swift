@preconcurrency import CoreBluetooth

/// The CoreBluetooth calls the connection logic makes.
///
/// A protocol for one reason: a `CBPeripheral` cannot be made in a test. With
/// these calls behind it, `swift test` runs the real connection logic against
/// a stand-in that counts them.
@MainActor protocol StrapRadio: AnyObject {
    /// Makes the central manager when there is none.
    func radioOpen()
    /// Releases the central manager.
    func radioClose()
    /// Finds the wanted strap and connects to it. Bluetooth is on.
    func radioFind()
    /// Whether there is a peripheral to connect to.
    var radioHasTarget: Bool { get }
    /// Leaves a connect pending on the target.
    func radioConnect()
    /// Drops the target's link or its pending connect.
    func radioCancel()
    /// Whether the system holds no connection to the target any more, for this
    /// app or another one.
    var radioLinkIsGone: Bool { get }
    /// Starts the service discovery on the fresh link.
    func radioDiscover()
    /// Subscribes again to the strap's own channels that are not notifying.
    func radioResubscribe()
    /// Whether the command characteristic is ready.
    var radioCanWrite: Bool { get }
    /// Writes one payload to the command characteristic.
    func radioWrite(_ payload: Data, withResponse: Bool)
}

extension Strap: StrapRadio {
    func radioOpen() {
        guard manager == nil else { return }
        #if os(iOS)
        // With a restore identifier, iOS remembers THIS manager: after the
        // system kills and relaunches the app, centralManager(_:
        // willRestoreState:) hands the strap back instead of the link
        // dying with the app. macOS has no state restoration and ignores it.
        if let restoreIdentifier {
            manager = CBCentralManager(delegate: self, queue: nil,
                                       options: [CBCentralManagerOptionRestoreIdentifierKey: restoreIdentifier])
            return
        }
        #endif
        manager = CBCentralManager(delegate: self, queue: nil)
    }

    func radioClose() {
        // Late callbacks of the old manager must not reach the next connection.
        // The peripherals' own go with ``forgetPeripherals()``.
        manager?.delegate = nil
        manager = nil
    }

    func radioFind() {
        guard let manager, let wanted = wantedIdentifier else { return }
        // A peripheral adopted from a state restoration comes first:
        // reattach a link that is still up, connect one that is down.
        if let adopted = wantedPeripheral, adopted.identifier.uuidString == wanted {
            if Self.restoreDecision(
                restored: [RestoredStrap(identifier: wanted, isConnected: adopted.state == .connected)],
                target: wanted) == .adoptConnected {
                // didConnect does not fire for a link that never dropped.
                peripheral = adopted
                connectedIdentifier = wanted
                linkCameUp(restored: true)
            } else {
                issueConnect()
            }
            return
        }
        // A strap this device connected to before is cached by iOS: retrieve
        // it directly (no scan needed, instant connect). Only scan when the
        // cache does not know it, and stop the scan the moment it answers.
        if let uuid = UUID(uuidString: wanted),
           let cached = manager.retrievePeripherals(withIdentifiers: [uuid]).first {
            wantedPeripheral = cached
            cached.delegate = self
            issueConnect()
        } else {
            manager.scanForPeripherals(withServices: [Channel.service],
                                       options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
        }
    }

    /// The connected peripheral when there is one, else the wanted one: a
    /// connect that failed never set ``peripheral``.
    private var target: CBPeripheral? { peripheral ?? wantedPeripheral }

    var radioHasTarget: Bool { manager != nil && target != nil }

    func radioConnect() {
        guard let target else { return }
        manager?.connect(target)
    }

    func radioCancel() {
        guard let target else { return }
        manager?.cancelPeripheralConnection(target)
    }

    var radioLinkIsGone: Bool {
        guard let manager, let target else { return true }
        guard target.state == .disconnected else { return false }
        // Our own state only says that this app let go. The system can hold
        // the connection a while longer, or for another app.
        return !manager.retrieveConnectedPeripherals(withServices: [Channel.service, Channel.heartRateService])
            .contains { $0.identifier == target.identifier }
    }

    func radioDiscover() {
        // Discover EVERYTHING, not just the fd4b service: asking for
        // [Channel.service] alone means 180D can never appear in
        // `services` and the 2A37 live heart rate goes dead.
        peripheral?.discoverServices(nil)
    }

    func radioResubscribe() {
        guard let peripheral else { return }
        for service in peripheral.services ?? [] where service.uuid == Channel.service {
            for c in service.characteristics ?? [] where Channel.strapNotifies.contains(c.uuid) && !c.isNotifying {
                peripheral.setNotifyValue(true, for: c)
            }
        }
    }

    var radioCanWrite: Bool { peripheral != nil && writeChar != nil }

    func radioWrite(_ payload: Data, withResponse: Bool) {
        guard let peripheral, let writeChar else { return }
        peripheral.writeValue(payload, for: writeChar, type: withResponse ? .withResponse : .withoutResponse)
    }
}

/// Asks iOS not to suspend the app while the reconnect cooldown runs, or a
/// ``Strap/renewLink()``.
///
/// A timer stops while the app is suspended, and with no connect pending
/// nothing would ever wake the app again. iOS grants some time, not always the
/// whole cooldown. When it says the time is up, `onTimeUp` runs before the app
/// is suspended, and issues the connect right then: CoreBluetooth holds a
/// pending connect for a suspended app. On macOS this does nothing.
final class BackgroundHold: Sendable {
    /// Signalled when the wait is over.
    let done = DispatchSemaphore(value: 0)

    init(seconds: TimeInterval, onTimeUp: @escaping @MainActor @Sendable () -> Void) {
        #if os(iOS)
        let done = done
        // iOS runs the block on a background queue and holds off suspension
        // until it returns. When time is up it runs the block a second time,
        // with `expired` true; when it grants nothing, that is the only call.
        ProcessInfo.processInfo.performExpiringActivity(withReason: "Reconnect to the strap") { expired in
            if expired {
                DispatchQueue.main.sync { MainActor.assumeIsolated { onTimeUp() } }
                done.signal()
            } else {
                _ = done.wait(timeout: .now() + seconds)
            }
        }
        #endif
    }

    /// A connection that is freed during the cooldown takes its hold with it.
    deinit { release() }

    /// The wait is over: iOS may suspend the app again. Harmless when repeated.
    func release() {
        done.signal()
    }
}
