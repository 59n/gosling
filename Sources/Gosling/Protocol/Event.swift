import Foundation

/// A spontaneous event the strap pushes on its own (frame type 0x30).
///
/// # What these are
///
/// Not every notification is an answer. The strap pushes event packets with
/// no command asking for them: all 15 notifications in our append-only event
/// log (2026-12-12/13) are type 0x30. Some arrive in pairs about
/// two seconds after a connect; some arrive mid-session with no provocation.
///
/// # Shape (decoded from those 15 captures)
///
/// ```
/// offset  size  field
/// 8       1     Type = 0x30
/// 9       1     Sequence: the strap's own counter (unrelated to ours)
/// 10-11   2     Event code (LE u16)
/// 12-15   4     Timestamp (LE u32, unix seconds)
/// 16-17   2     Event-packet counter (LE u16, the strap's running count)
/// 18-19   2     Body length (LE u16)
/// 20+     N     Event body, code-specific
/// ..      4     CRC (LE u32, after the body)
/// ```
///
/// The layout matches all 15 captures: every frame's body-length field
/// equals the body that follows it. The timestamp check is solid too: every captured
/// frame's u32 decodes to a December 2026 date matching the session.
public struct EventPacket: Equatable, Sendable {
    /// The strap's own sequence counter for this event. Its events, its
    /// count; unrelated to the app's request seq.
    public let seq: UInt8

    /// The event code (LE u16 at offsets 10-11).
    ///
    /// Codes seen in captures, named by their observed behaviour:
    ///
    /// - **0x01 Error** - a subsystem hit a problem (12-byte body).
    /// - **0x03 Battery level** - a periodic status push (20-byte body);
    ///   its first three fields decode as state of charge x10, millivolts
    ///   and a charge bit across 19 live bodies.
    /// - **0x09 On-body** / **0x0a Off-body** - the worn/removed signal
    ///   (empty bodies).
    /// - **0x0b Connected** / **0x0c Disconnected** - arrive as pairs across
    ///   reconnect cycles (empty bodies).
    /// - **0x17** - seen next to connects while a connection already
    ///   existed (empty body).
    /// - **0x1d 10-minute data-collection tick** - 13 copies at exact
    ///   10-minute spacing with an incrementing body counter (12-byte
    ///   body).
    /// - **0x24** - seen once next to a sensor reset (empty body).
    /// - **0x6e Charge status snapshot** - posted 3s after every 0x1d tick
    ///   (8-byte body).
    /// - **0x74** and **0x78** - each seen live; bodies kept raw.
    ///
    /// Observed behaviour: 0x01+0x09 always arrive as a pair ~2s after a
    /// connect; 0x03 arrives alone mid-session; 0x1d ticks every 10 minutes
    /// with a 0x6e charge snapshot 3s later.
    public let code: UInt16

    /// When the strap says this happened: unix seconds, LE u32 at offsets
    /// 12-15. Verified against capture times in all 15 samples.
    public let timestamp: UInt32

    /// The strap's running event-packet counter (LE u16 at offsets 16-17).
    /// It climbs across a session; the 0x09 captures showed values from
    /// 7536 to 25231 while the body stayed empty.
    public let counter: UInt16

    /// The code-specific body, after the counter and body-length fields
    /// (offset 20, up to the trailing CRC). Kept raw until the codes are
    /// named.
    public let body: [UInt8]

    /// Parses an event from a type-0x30 ``Frame``. Returns nil when the
    /// frame is too short to carry the header (type, seq, code, timestamp,
    /// counter, body length).
    public init?(frame: Frame) {
        let bytes = frame.raw
        guard bytes.count >= 20 else { return nil }
        self.seq = bytes[9]
        self.code = UInt16(bytes[10]) | UInt16(bytes[11]) << 8
        self.timestamp = Frame.le32(bytes, 12)
        self.counter = UInt16(bytes[16]) | UInt16(bytes[17]) << 8
        self.body = Array(bytes[20..<(bytes.count - 4)])
    }

    /// The timestamp as a `Date`, for humans.
    public var date: Date {
        Date(timeIntervalSince1970: TimeInterval(timestamp))
    }
}