import Foundation

/// One second of live step counting: the 36-byte type-0x29 packet, decoded.
///
/// # What this is
///
/// The strap's realtime step stream, new in firmware 50.44 (absent from
/// 50.41). Switching it on is command 0xA0 (`TOGGLE_REALTIME_STEPS`,
/// ``Strap/toggleLiveSteps(on:)``); while it runs, the strap pushes one of
/// these packets on the sensor-data characteristic every second, carrying
/// the IMU's on-chip pedometer count. The step count is the ICM-45686's
/// own pedometer reading into the strap's +0x1A12 slot, rebroadcast on a
/// fixed 1 Hz cadence: it is NOT an event-driven "a step happened" notify.
///
/// # Live test (2026-12-15, test strap on-wrist)
///
/// `0xA0 01` → result byte 1, console logs "Live Steps Data On". Then
/// 36-byte 0x29 packets arrived on the data characteristic at **exactly
/// 1 Hz** (90 packets in 90 s), packet counter climbing 0..89. The step
/// count at @20 **moved** (8 → 27 while the wearer walked). `0xA0 00` →
/// result byte 2, stream stopped within a second. The golden fixture
/// `live-steps-20261215` carries the real frames.
///
/// # Wire layout (frame offsets; verified against the capture above)
///
/// ```
/// 8        1     Type = 0x29
/// 9        1     Sender sequence (0x01 on every captured packet)
/// 10-13    4     Packet counter   (u32 LE; measured 0..89 over 90 s)
/// 14-17    4     Unix seconds     (u32 LE)
/// 18-19    2     Raw u16          (constant 18350 in all 90 packets;
///                                  meaning unpinned -> undecodedTail)
/// 20-21    2     Step count       (u16 LE; measured 8 -> 27 walking)
/// 22       1     Status           (0x01 in all 90 packets; meaning open)
/// 23-31    9     Zero padding
/// 32-35    4     CRC32            (handled by ``Frame``)
/// ```
///
/// # Behaviour notes (from the firmware, fw-50.41-vs-50.44.md §5)
///
/// - The switch arms a timer of 432,000 ticks. Ticks in that task are
///   100 ms, so it switches itself off after **12 hours** and has to be
///   re-enabled. *Verified* for the number, *inferred* for the unit.
/// - If the link is busy, a packet is held back and a newer one replaces
///   it, so consumers should expect the latest value, not every value.
/// - Switching on and off writes event sub-events 19 and 20.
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

    /// The step count: u16 LE at frame offset 20. The ICM-45686 IMU's
    /// on-chip pedometer reading, rebroadcast at 1 Hz. Measured moving
    /// 8 → 27 while the wearer walked (2026-12-15), so it is a real
    /// count, not a constant.
    public let stepCount: UInt16

    /// The status byte at frame offset 22. Read **0x01 in all 90
    /// captured packets**; meaning open (shipped as measured, not named).
    public let status: UInt8

    // MARK: - The rest, raw

    /// The bytes with no attested meaning, in frame order: the u16 at
    /// @18-19 (constant 18350 across the capture, meaning unpinned) and
    /// the 9 zero-padding bytes at @23..31.
    public let undecodedTail: [UInt8]

    // MARK: - Parsing

    /// Parses a 36-byte live-steps packet (type 0x29) from a frame.
    /// Returns nil when the frame's type is not 0x29 or it is too short.
    public init?(frame: Frame) {
        let bytes = frame.raw
        guard frame.kind == .liveSteps else { return nil }
        guard bytes.count >= 23 else { return nil }
        self.packetCounter = Frame.le32(bytes, 10)
        self.unixTime = Frame.le32(bytes, 14)
        self.stepCount = Frame.le16(bytes, 20)
        self.status = bytes[22]

        var tail: [UInt8] = [bytes[18], bytes[19]]   // unpinned u16
        if bytes.count > 23 {
            tail += Array(bytes[23..<(bytes.count - 4)])  // zero padding
        }
        self.undecodedTail = tail
    }

    // MARK: - Conveniences

    /// When this packet was sent, as a `Date`, for humans.
    public var date: Date {
        Date(timeIntervalSince1970: TimeInterval(unixTime))
    }
}