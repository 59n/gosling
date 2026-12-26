@preconcurrency import CoreBluetooth

/// A strap the browser found advertising.
public struct StrapDevice: Hashable, Sendable {
    /// The peripheral's identifier (a UUID string on iOS/macOS).
    public let identifier: String

    /// The advertised name, when the strap offered one.
    public let name: String?

    /// The advertised RSSI in dBm, when the advertisement carried one.
    public let rssi: Int?
}

/// What the browser does on start(), stop() and a Bluetooth power change.
/// Pure, so the restart decision is testable without a phone: the
/// CoreBluetooth callbacks cannot run in `swift test`, the plan they call
/// is the decision (same pattern as `ReconnectPolicy` and `NotifyPlan`).
enum ScanPlan {
    /// What to do.
    enum Action: Equatable {
        /// No manager yet: create one. The power callback starts the scan
        /// once Bluetooth is on.
        case createManager
        /// Scan now: the manager exists and Bluetooth is powered.
        case scan
        /// Nothing: the manager exists but Bluetooth is not on yet (the
        /// power callback scans then), or a scan is already running.
        case wait
    }

    /// The action for ``StrapBrowser/start()``. A repeated start() while a
    /// scan is running waits, so calling it repeatedly is harmless, and a
    /// start() after ``StrapBrowser/stop()`` scans again on the kept
    /// manager.
    static func onStart(managerExists: Bool, poweredOn: Bool, isScanning: Bool) -> Action {
        guard managerExists else { return .createManager }
        return poweredOn && !isScanning ? .scan : .wait
    }

    /// Whether a Bluetooth power callback should scan: only a poweredOn for
    /// a browser that wants a scan (start() called, no stop() since). A
    /// stop() before Bluetooth powered on keeps the callback from scanning.
    static func scansOnPowerOn(wantsScan: Bool, poweredOn: Bool) -> Bool {
        wantsScan && poweredOn
    }
}

/// Finds straps around the Mac or iPhone.
///
/// Wraps `CBCentralManager`: start it, get every strap that answers the
/// scan, connect with ``Strap``. Scanning filters on the 5.0 service
/// UUID, so random peripherals never reach your code.
public final class StrapBrowser: NSObject {
    /// Called for every strap the scan finds, on the manager's queue.
    /// Called again if the same strap re-advertises; de-duplicate if you care.
    public var onStrapFound: ((StrapDevice) -> Void)?

    /// Called when Bluetooth power changes, so you can tell "no straps" from
    /// "Bluetooth is off".
    public var onPowerChange: ((CBManagerState) -> Void)?

    private var manager: CBCentralManager?

    /// Whether a scan is wanted: ``start()`` sets it, ``stop()`` clears it.
    /// A manager created before Bluetooth powered on scans from the power
    /// callback only while this is true, so a stop() before power-on keeps
    /// the browser stopped.
    var wantsScan = false

    /// Starts scanning for straps. Safe to call repeatedly: a scan that is
    /// already running is left alone, and after ``stop()`` it scans again
    /// on the kept manager.
    public func start() {
        wantsScan = true
        switch ScanPlan.onStart(managerExists: manager != nil,
                                poweredOn: manager?.state == .poweredOn,
                                isScanning: manager?.isScanning ?? false) {
        case .createManager:
            manager = CBCentralManager(delegate: self, queue: nil)
        case .scan:
            manager?.scanForPeripherals(withServices: [Channel.service],
                                        options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
        case .wait:
            break
        }
    }

    /// Stops scanning. ``start()`` can follow: it scans again on the kept
    /// manager, and a stop() before Bluetooth powered on keeps the power
    /// callback from starting a scan.
    public func stop() {
        wantsScan = false
        manager?.stopScan()
    }
}

extension StrapBrowser: CBCentralManagerDelegate {
    /// Bluetooth changed state. CoreBluetooth calls this; an app never does.
    ///
    /// Reports the state on ``onPowerChange`` and starts scanning once
    /// Bluetooth is on, while ``start()`` wants a scan.
    public func centralManagerDidUpdateState(_ central: CBCentralManager) {
        onPowerChange?(central.state)
        if ScanPlan.scansOnPowerOn(wantsScan: wantsScan, poweredOn: central.state == .poweredOn) {
            central.scanForPeripherals(
                withServices: [Channel.service],
                options: [CBCentralManagerScanOptionAllowDuplicatesKey: false]
            )
        }
    }

    /// A strap answered the scan. CoreBluetooth calls this; an app never does.
    ///
    /// Reports it on ``onStrapFound``.
    public func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        let device = StrapDevice(
            identifier: peripheral.identifier.uuidString,
            name: peripheral.name ?? advertisementData[CBAdvertisementDataLocalNameKey] as? String,
            rssi: RSSI.intValue
        )
        onStrapFound?(device)
    }
}