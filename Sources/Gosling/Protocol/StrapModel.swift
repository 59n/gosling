/// Which strap model the hello says it is.
///
/// The serial prefix is how the strap says what it is: a serial starting
/// "5AM" is an MG, one starting "5AG" is a 5.0. Unknown is NOT an MG: the
/// absence of a known prefix is not evidence of anything, so MG-only
/// features (ECG, for one) stay off until the strap attests to it.
public enum StrapModel: String, Sendable, Equatable {
    /// WHOOP 5.0. Serial prefix "5AG".
    case fiveZero

    /// WHOOP MG. Serial prefix "5AM".
    case mg

    /// Any other serial, including the empty one. Not an MG.
    case unknown

    /// Maps a serial to a model. Surrounding whitespace is trimmed and the
    /// prefix match is case-insensitive. Anything that does not carry a
    /// known prefix is ``unknown``.
    public static func from(serial: String) -> StrapModel {
        let trimmed = serial.trimmingCharacters(in: .whitespaces).uppercased()
        if trimmed.hasPrefix("5AM") { return .mg }
        if trimmed.hasPrefix("5AG") { return .fiveZero }
        return .unknown
    }

    /// Maps what the strap says about itself in the standard Device
    /// Information service to a model. The model number (0x2A24) is the
    /// strap's own statement and decides first: observed on real straps,
    /// "MG" on an MG and "5.0" on a plain 5.0 (trimmed and case-insensitive
    /// like the serial rule). Then the hardware revision ("WG50_r52"
    /// observed on a 5.0; the field's MG carries "WS50_r03", which is not
    /// WG50). Then the serial prefix rule above. When the hardware says
    /// WG50 but the serial says 5AM the two contradict, and the answer is
    /// ``unknown``: neither can be trusted.
    public static func from(modelNumber: String?, serial: String?, hardwareRevision: String?) -> StrapModel {
        if let modelNumber {
            let trimmed = modelNumber.trimmingCharacters(in: .whitespaces).uppercased()
            if trimmed == "MG" { return .mg }
            if trimmed == "5.0" { return .fiveZero }
        }
        if let hardwareRevision, hardwareRevision.uppercased().contains("WG50") {
            if let serial,
               serial.trimmingCharacters(in: .whitespaces).uppercased().hasPrefix("5AM") {
                return .unknown   // 5.0 hardware, MG serial: contradiction
            }
            return .fiveZero
        }
        if let serial {
            return from(serial: serial)
        }
        return .unknown
    }
}