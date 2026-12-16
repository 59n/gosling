/// What the strap says about itself in the standard Device Information
/// service (0x180A).
///
/// Unlike the hello (the strap's private fd4b handshake), the DIS fields
/// are the Bluetooth SIG's own: plain GATT reads of a standard service,
/// readable without a bond, and gosling sends no command for them. They
/// are read on every connect; the five fields land one at a time as the
/// reads complete.
///
/// Observed on real straps: a plain 5.0 reports Model Number "5.0",
/// Serial "5AG…", Hardware Revision "WG50_r52", Manufacturer "WHOOP
/// Inc."; an MG reports Model Number "MG". The model number is the
/// strap's own statement and wins over the serial prefix: one MG in the
/// field carries serial "MGB…" and hardware revision "WS50_r03".
public struct DeviceInfo: Equatable, Sendable {
    /// Model Number (0x2A24): the strap's own statement of its model.
    /// The deciding field for ``model``.
    public var modelNumber: String?

    /// Serial Number (0x2A25). Observed "5AG…" on a plain 5.0.
    public var serialNumber: String?

    /// Firmware Revision (0x2A26).
    public var firmwareRevision: String?

    /// Hardware Revision (0x2A27). Observed "WG50_r52" on a plain 5.0.
    public var hardwareRevision: String?

    /// Manufacturer Name (0x2A29). Observed "WHOOP Inc.".
    public var manufacturerName: String?

    /// Creates an empty reading: every field nil until a DIS read lands.
    public init() {}

    /// Which model the DIS fields say this strap is, the model number
    /// first and the serial prefix last
    /// (``StrapModel/from(modelNumber:serial:hardwareRevision:)``).
    /// ``StrapModel/unknown`` until enough
    /// has arrived: an empty `DeviceInfo()` reports unknown.
    public var model: StrapModel {
        StrapModel.from(modelNumber: modelNumber,
                        serial: serialNumber,
                        hardwareRevision: hardwareRevision)
    }
}