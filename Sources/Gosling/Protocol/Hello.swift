/// What the strap says about itself in a hello reply.
///
/// The hello is the first command of every session: the app writes a fixed
/// 16-byte frame (cmd 0x91) to the hello characteristic, the strap answers
/// with a 128-byte response carrying its entire identity: serial, firmware
/// version, battery, version hash, strap signature, lock state and more.
///
/// The field offsets below are confirmed byte-for-byte against captured
/// session logs (see the `hello-session-20261213` and `locked-hello`
/// fixtures).
public struct Hello: Equatable, Sendable {
    /// The strap's serial, as ASCII text (e.g. "0000000000").
    public let serial: String

    /// The firmware version as "major.minor.patch.build" (e.g. "50.44.1.0").
    public let firmware: String

    /// Battery percentage. The wire carries tenths of a percent as a u32.
    public let batteryPercent: Double

    /// Whether the strap is charging right now.
    public let charging: Bool

    /// The firmware version hash, as hex text. Changes with every firmware
    /// revision; two straps on the same firmware reported the same hash
    /// (50.43.2 and 50.44.1, one 5.0 and one MG).
    public let versionHashHex: String?

    /// The strap signature, as hex text: a per-strap identity value.
    /// It stays the same across firmware updates, so treat it like the
    /// serial: private to the wearer. The bundled fixtures carry zeros.
    public let strapSignatureHex: String?

    /// The lock state, when the reply carried one (revision 3 replies with a
    /// body of at least 111 bytes do). Nil on any other revision. That
    /// includes revision 1, which Gosling asks for when a strap refuses
    /// revision 3: nil means "not reported", not "unlocked".
    public let lock: LockState?

    /// Whether the strap reported itself on-wrist.
    public let onWrist: Bool?

    /// Which model the serial says this strap is (MG vs 5.0). Serial prefix
    /// is the strap's attestation; ``StrapModel/unknown`` is not an MG.
    public var model: StrapModel { StrapModel.from(serial: serial) }

    /// The lock state as the strap reported it.
    public enum LockState: Equatable, Sendable {
        /// Locked: the strap answers the hello but refuses history and live
        /// streams to this client.
        case locked
        /// Unlocked: the strap serves history and live streams.
        case unlocked
        /// The strap reported its lock state as not yet determined.
        case notInitialised
    }

    // Body offsets into the hello reply, as captured.
    static let offsetBattery = 1          // u32, tenths of a percent
    static let offsetCharging = 5         // u8
    static let offsetSerial = 14          // 11 bytes, ASCII, NUL-padded
    static let offsetVersionHash = 25     // 24 bytes -> hex text
    static let offsetStrapSignature = 49  // 30 bytes -> hex text
    static let offsetFirmware = 91        // 3 x u8 + u32 build
    static let offsetHrBroadcast = 101    // u8, non-zero = on
    static let offsetOnWrist = 102        // u8, 1 = on wrist
    static let offsetError = 103          // bit field: 0x40 = LOCKED, 0x80 = lock uninitialised
    static let offsetLockCounter = 107    // u32, a lock-related counter (seconds)
    static let lockInfoMinLength = 111
    static let lockRevision: UInt8 = 3    // body[0]: the only revision whose lock bits are verified

    /// Parses a hello reply body from a ``Response``. Returns nil when the
    /// body is too short or the serial bytes are not text.
    public init?(response: Response) {
        guard let batteryRaw = response.le32(Self.offsetBattery) else { return nil }
        guard let serialBytes = response.bytes(Self.offsetSerial, 11) else { return nil }
        let serial = serialBytes.prefix(while: { $0 != 0 })
        guard !serial.isEmpty, let serialText = String(bytes: serial, encoding: .ascii) else { return nil }
        self.serial = serialText
        self.batteryPercent = Double(batteryRaw) / 10.0
        self.charging = (response.byte(Self.offsetCharging) ?? 0) != 0
        if let hash = response.bytes(Self.offsetVersionHash, 24) {
            self.versionHashHex = hash.map { String(format: "%02x", $0) }.joined()
        } else {
            self.versionHashHex = nil
        }
        if let sig = response.bytes(Self.offsetStrapSignature, 30) {
            self.strapSignatureHex = sig.map { String(format: "%02x", $0) }.joined()
        } else {
            self.strapSignatureHex = nil
        }
        if let a = response.byte(Self.offsetFirmware),
           let b = response.byte(Self.offsetFirmware + 1),
           let c = response.byte(Self.offsetFirmware + 2) {
            let build = response.le32(Self.offsetFirmware + 3) ?? 0
            self.firmware = "\(a).\(b).\(c).\(build)"
        } else {
            self.firmware = "?"
        }
        if let wrist = response.byte(Self.offsetOnWrist) {
            self.onWrist = wrist == 1
        } else {
            self.onWrist = nil
        }
        let error = response.byte(Self.offsetError) ?? 0
        if response.byte(0) == Self.lockRevision, response.body.count >= Self.lockInfoMinLength {
            if error & 0x80 != 0 {
                self.lock = .notInitialised
            } else if error & 0x40 != 0 {
                self.lock = .locked
            } else {
                self.lock = .unlocked
            }
        } else {
            self.lock = nil
        }
    }
}
