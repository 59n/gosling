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

    /// Starts scanning for straps. Safe to call repeatedly; scans only once.
    public func start() {
        guard manager == nil else { return }
        manager = CBCentralManager(delegate: self, queue: nil)
    }

    /// Stops scanning.
    public func stop() {
        manager?.stopScan()
    }
}

extension StrapBrowser: CBCentralManagerDelegate {
    /// Bluetooth changed state. CoreBluetooth calls this; an app never does.
    ///
    /// Reports the state on ``onPowerChange`` and starts scanning once
    /// Bluetooth is on.
    public func centralManagerDidUpdateState(_ central: CBCentralManager) {
        onPowerChange?(central.state)
        if central.state == .poweredOn {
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