import Foundation

/// One second of live step counting: the 36-byte type-0x29 packet, decoded.
///
/// # What this is
///
/// The strap's realtime step stream, new in firmware 50.44 (absent from
/// 50.41). Switching it on is command 0xA0 (`TOGGLE_REALTIME_STEPS`,
/// ``Strap/toggleLiveSteps(on:)``); while it runs, the strap pushes one of
/// these packets on the sensor-data characteristic every second, carrying
/// the strap's running step count. It arrives on a fixed 1 Hz cadence
/// whether or not a step happened: read the latest value, not the number
/// of packets.
///
/// # Live test (2026-12-15, test strap on-wrist)
///
/// `0xA0 01` → reply result 1, console logs "Live Steps Data On". Then
/// 36-byte 0x29 packets arrived on the data characteristic at **exactly
/// 1 Hz** (90 packets in 90 s), packet counter climbing 0..89. The step
/// count at @20 **moved** (8 → 27 while the wearer walked). `0xA0 00` →
/// reply result 1 too, stream stopped within a second. (The reply bytes are
/// `24 03 a0 02 01`: the 02 is the echoed sequence number of the command,
/// the 01 after it is the result.) The golden fixture
/// `live-steps-20261215` carries the real frames.
///
/// # Wire layout (frame offsets; verified against the capture above)
///
/// ```
/// 8        1     Type = 0x29
/// 9        1     Sender sequence (0x01 on every captured packet)
/// 10-13    4     Packet counter   (u32 LE; measured 0..89 over 90 s)
/// 14-17    4     Unix seconds     (u32 LE)
/// 18-19    2     Sub-second stamp (u16 LE, 32,768ths of a second)
/// 20-21    2     Step count       (u16 LE; measured 8 -> 27 walking)
/// 22       1     Status           (0x01 in all 90 packets; meaning open)
/// 23-31    9     Zero padding
/// 32-35    4     CRC32            (handled by ``Frame``)
/// ```
///
/// # Behaviour notes
///
/// - Other reports say the stream switches itself off after about 12
///   hours. Not yet measured here: an app that wants it all day should
///   switch it on again every few hours.
/// - Expect gaps: treat each packet as the latest count, not as one of an
///   unbroken series.
public struct LiveStepsSample: Equatable, Sendable {
    // MARK: - Attested fields

    /// The strap's packet counter: u32 LE at frame offset 10. Measured
    /// 0..89 across the 90 captured packets, climbing exactly with the
    /// 1 Hz cadence. A stream-local counter (it restarts at 0 on every
    /// `0xA0 01`), NOT a lifetime record index.
    public let packetCounter: UInt32

    /// When this packet was sent: unix seconds, u32 LE at frame offset
    /// 14. Measured 1797335770 onward, one per second.
    public let unixTime: UInt32

    /// The sub-second part of ``unixTime``, in 32,768ths of a second, at
    /// frame offsets 18-19: the same stamp as ``HistoricalRecord/subsecond``.
    /// It holds still within a session (18350, or 0.56 s, in the 90-packet
    /// test) and differs between sessions; all 323 captured packets sit on
    /// the stamp's hundredths grid.
    public let subsecond: UInt16

    /// The step count: u16 LE at frame offset 20, a running total
    /// rebroadcast at 1 Hz. Measured moving
    /// 8 → 27 while the wearer walked (2026-12-15), so it is a real
    /// count, not a constant.
    public let stepCount: UInt16

    /// The status byte at frame offset 22. Read **0x01 in all 90
    /// captured packets**; meaning open (shipped as measured, not named).
    public let status: UInt8

    // MARK: - The rest, raw

    /// The bytes with no attested meaning, in frame order: ``subsecond`` as
    /// it arrived (@18-19, kept so stored tails keep their shape) and the 9 zero-padding bytes at @23..31.
    public let undecodedTail: [UInt8]

    // MARK: - Parsing

    /// Parses a 36-byte live-steps packet (type 0x29) from a frame.
    /// Returns nil when the frame's type is not 0x29 or it is shorter than
    /// 36 bytes, the only size ever captured (323 packets). A shorter packet
    /// would be a layout nobody has checked, and its last four bytes are the
    /// CRC32, not data.
    public init?(frame: Frame) {
        let bytes = frame.raw
        guard frame.kind == .liveSteps else { return nil }
        guard bytes.count >= 36 else { return nil }
        self.packetCounter = Frame.le32(bytes, 10)
        self.unixTime = Frame.le32(bytes, 14)
        self.subsecond = Frame.le16(bytes, 18)
        self.stepCount = Frame.le16(bytes, 20)
        self.status = bytes[22]

        // The sub-second stamp, kept for shape, then the zero padding.
        self.undecodedTail = [bytes[18], bytes[19]] + bytes[23..<(bytes.count - 4)]
    }

    // MARK: - Conveniences

    /// When this packet was sent, as a `Date`, for humans.
    public var date: Date {
        Date(timeIntervalSince1970: TimeInterval(unixTime))
    }
}