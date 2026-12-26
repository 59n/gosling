/// A live realtime sensor sample (type 0x28, REALTIME_DATA).
///
/// # Why this type matters
///
/// One of the strap's two live heart-rate sources, next to the standard
/// Heart Rate service (0x2A37, ``Strap/onHeartRate``). The drain's 0x2F
/// packets are history only. This stream needs ``Strap/armRealtimeHR()``
/// and costs strap battery; the standard service needs nothing.
///
/// # Wire layout (verified on the test strap, 2026-12-14)
///
/// The payload starts at frame offset 10, right after type+seq (there is NO
/// command code on a push frame; ``Frame``'s `command` property reads the
/// timestamp's first byte for these). Payload-relative:
///
/// ```
/// +0   4  timestamp   u32 LE (unix seconds)
/// +4   2  subseconds  u16 LE (32,768ths of a second)
/// +6   1  heart_rate  u8  (bpm)
/// +7   1  rr_count    u8  (usually 0 on the realtime stream)
/// +8   N  rr[]        u16 LE each, in ms
/// ```
///
/// ``Frame`` hands back `params` from offset 11, one byte into the payload,
/// so the fields below sit one byte EARLIER in `params` than payload-relative
/// (heart_rate at params[5]). Captured frame that proved it:
/// `AA 1 18 0 1 0 22 E1 | 28 02 | 20 7B 1F 6B | C2 35 | 35 | 01 | 18 04 | …`
/// → ts 1797213984, 53 bpm, rr_count 1, one 1048 ms R-R.
public struct RealtimeSample: Equatable, Sendable {
    /// Heart rate in bpm, when the byte is in a plausible range (30-220).
    public let heartRate: Int?

    /// R-R intervals in ms carried by this sample (usually empty: the
    /// realtime stream reports rr_count = 0 and the R-R comes from elsewhere).
    public let rrMillis: [Int]

    /// The sub-second part of the timestamp, in 32,768ths of a second: the
    /// same stamp as ``HistoricalRecord/subsecond``. All 49 captured
    /// samples sit on its hundredths grid, and all read above 99, so it is
    /// not a count of centiseconds.
    public let subsecond: UInt16

    /// The params bytes exactly as they arrived, for dumps and re-parsing.
    public let params: [UInt8]

    /// Parses a realtime sample from a type-0x28 ``Frame``.
    ///
    /// The heart-rate byte is read at `params[5]` (payload offset +6, one
    /// earlier than payload-relative because ``Frame``'s params start at
    /// offset 11). A sample whose HR byte falls outside 30-220 bpm reports
    /// nil: the wire carries 0 as "no reading yet" while the sensor warms up.
    public init?(frame: Frame) {
        guard frame.kind == .realtimeData else { return nil }
        let params = frame.params
        self.params = params
        guard params.count >= 7 else { return nil }
        self.subsecond = Frame.le16(params, 3)
        let hr = Int(params[5])
        self.heartRate = (30...220).contains(hr) ? hr : nil
        let rrCount = Int(params[6])
        var rrs: [Int] = []
        var offset = 7
        for _ in 0..<min(rrCount, 8) {
            guard offset + 1 < params.count else { break }
            let v = Int(params[offset]) | Int(params[offset + 1]) << 8
            if v > 0 { rrs.append(v) }
            offset += 2
        }
        self.rrMillis = rrs
    }
}