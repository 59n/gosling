/// The strap's state of charge, decoded from the standard Bluetooth
/// Battery service (0x180F).
///
/// Unlike the hello's battery figure (``Hello/batteryPercent``, a one-shot
/// reading that rides the private fd4b handshake), the Battery Level
/// characteristic (0x2A19) is a standard GATT value: readable unbonded,
/// subscribable for live updates, and gosling sends no command for it. The
/// value is a single byte holding the level as a percentage.
public enum BatteryLevel {

    /// Decodes one Battery Level (0x2A19) payload.
    ///
    /// The standard characteristic is one byte holding the level as a
    /// percentage. Returns nil for empty input or a first byte above 100
    /// (not a valid percentage); otherwise the level as an ``Int``. Extra
    /// bytes are ignored: the standard value is one byte.
    ///
    /// - Parameter bytes: the characteristic's raw value.
    /// - Returns: the level in percent (0 to 100), or nil when the payload
    ///   is empty or the first byte is not a valid percentage.
    public static func percent(from bytes: [UInt8]) -> Int? {
        guard let first = bytes.first, first <= 100 else { return nil }
        return Int(first)
    }
}
