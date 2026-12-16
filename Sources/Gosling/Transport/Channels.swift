@preconcurrency import CoreBluetooth

/// The fd4b characteristic map: which BLE characteristic carries what.
///
/// 5.0 straps expose one service, `fd4b0001`, with a family
/// of characteristics under it. The map below is the one every session log
/// used.
///
/// The console channels (`consoleIn` / `consoleOut`) are internal: the
/// harness's tests and tools use them, apps never do.
public enum Channel {
    /// The service every 5.0 strap exposes. Scanning filters on it, so
    /// random peripherals never reach your code.
    public static var service: CBUUID { CBUUID(string: "fd4b0001-cce1-4033-93ce-002d5875f58a") }

    /// App -> strap commands, including the fixed 16-byte client hello that
    /// opens every session. Writable.
    public static var commandToStrap: CBUUID { CBUUID(string: "fd4b0002-cce1-4033-93ce-002d5875f58a") }

    /// Strap -> app frames, including the hello reply and every response.
    /// Notify. This is where the strap talks.
    public static var commandFromStrap: CBUUID { CBUUID(string: "fd4b0003-cce1-4033-93ce-002d5875f58a") }

    /// Events (notify). Part of the protocol table; the current tools do not
    /// read it.
    public static var events: CBUUID { CBUUID(string: "fd4b0004-cce1-4033-93ce-002d5875f58a") }

    /// Sensor data (notify): the live stream apps want. Part of the protocol
    /// table; the live-steps stream (type 0x29) rides this channel.
    public static var sensorData: CBUUID { CBUUID(string: "fd4b0005-cce1-4033-93ce-002d5875f58a") }

    /// Diagnostics channel. Observed live: it carries a constant binary stream, present before and after commands.
    /// Not the data apps want, but it is how you know the link is alive.
    public static var memoryFault: CBUUID { CBUUID(string: "fd4b0007-cce1-4033-93ce-002d5875f58a") }

    /// Debug console, input side. Internal, not public API: app builders
    /// never touch it.
    static var consoleIn: CBUUID { CBUUID(string: "fd4b0008-cce1-4033-93ce-002d5875f58a") }

    /// Debug console, output side. Internal, not public API.
    static var consoleOut: CBUUID { CBUUID(string: "fd4b0009-cce1-4033-93ce-002d5875f58a") }

    /// The STANDARD Bluetooth Heart Rate service (0x180D), a second GATT
    /// service the strap exposes next to its own. Live heart rate rides
    /// HERE, not on the fd4b channels, and it works unbonded — which is why
    /// live HR arrives even when the strap refuses acknowledged writes.
    public static var heartRateService: CBUUID { CBUUID(string: "180D") }

    /// Heart Rate Measurement (0x2A37): the live bpm + R-R stream, inside
    /// ``heartRateService``. Subscribe with notify; every sample carries a
    /// flags byte, the bpm, and (when the flags say so) R-R intervals.
    public static var heartRateMeasurement: CBUUID { CBUUID(string: "2A37") }

    /// The STANDARD Bluetooth Device Information service (0x180A): what
    /// the strap says it is, in the fields the Bluetooth SIG defined.
    /// Read on every connect with plain GATT reads — readable unbonded,
    /// and gosling sends no command for it. The result lands on
    /// ``Strap/deviceInfo``.
    public static var deviceInformationService: CBUUID { CBUUID(string: "180A") }

    /// Model Number (0x2A24), inside ``deviceInformationService``. The
    /// strap's own statement of its model: observed on real straps, "5.0"
    /// on a plain 5.0 and "MG" on an MG — which is why it outranks the
    /// serial prefix (one MG in the field carries a non-5AM serial).
    public static var modelNumber: CBUUID { CBUUID(string: "2A24") }

    /// Serial Number (0x2A25), inside ``deviceInformationService``.
    /// Observed "5AG…" on a plain 5.0.
    public static var serialNumber: CBUUID { CBUUID(string: "2A25") }

    /// Firmware Revision (0x2A26), inside ``deviceInformationService``.
    public static var firmwareRevision: CBUUID { CBUUID(string: "2A26") }

    /// Hardware Revision (0x2A27), inside ``deviceInformationService``.
    /// Observed "WG50_r52" on a plain 5.0.
    public static var hardwareRevision: CBUUID { CBUUID(string: "2A27") }

    /// Manufacturer Name (0x2A29), inside ``deviceInformationService``.
    /// Observed "WHOOP Inc.".
    public static var manufacturerName: CBUUID { CBUUID(string: "2A29") }

    /// The STANDARD Bluetooth Battery service (0x180F): the strap's state
    /// of charge, in the fields the Bluetooth SIG defined. Read on every
    /// connect and subscribed for live updates with plain GATT reads —
    /// readable unbonded, and gosling sends no command for it. The result
    /// lands on ``Strap/batteryLevel``. The hello carries a battery figure
    /// too (``Hello/batteryPercent``), but only once per connect; this one
    /// keeps updating during the link.
    public static var batteryService: CBUUID { CBUUID(string: "180F") }

    /// Battery Level (0x2A19), inside ``batteryService``. One byte, 0 to
    /// 100 percent. Subscribe with notify and read once on connect; every
    /// notification carries the current level.
    public static var batteryLevel: CBUUID { CBUUID(string: "2A19") }
}
