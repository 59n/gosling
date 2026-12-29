import Foundation

/// A sensor record the strap pushes on frame type 0x2F: one second of
/// wear, in one of several shapes.
///
/// # Shapes, one type byte
///
/// Every shape starts with 0x2F at frame offset 8, and the byte after it
/// says which follows: 0x12 marks the 124-byte ``HistoricalRecord`` (the
/// strap's diary: HR, RR intervals, gravity, temperatures, sleep state,
/// ~86,400 a day, drained by ``HistorySync``), and 0x1a marks the
/// 88-byte ``RealtimeRecord`` (the optical front end's 24 Hz PPG
/// waveform for one second, rare: 360 records across a full day of Dec
/// 14 captures). The optional record shapes (markers 0x11 and 0x16, not
/// sent by a strap in its default configuration) decode to
/// ``PublishedRecord``; a Dec 15 finger capture carried 0x11 (every
/// frame's samples zero: why is open, the raw records do hold beats), and a
/// Dec 15 drain capture carried 0x16. Marker 0x10 decodes to
/// ``RawEcgRecord``. Markers 0x14 (raw optical, 2,140 bytes, issue #8)
/// and 0x15 (motion sensors, the live raw stream's layout) are not
/// decoded here; those frames arrive as
/// ``HistorySync/Event/unparsedRecord(_:)``, and ``OpticalRecord``
/// decodes the first.
/// (The marker byte is the record family number other clients write as
/// R16/R17/R18/R20/R21/R22: 0x10, 0x11, 0x12, 0x14, 0x15, 0x16.)
///
/// Each shape is its own type with its own doc comment carrying the
/// attestation (capture statistics, golden bytes). This enum is the wire-level facade: ``Frame/dataPacket``
/// returns it, and the common head (record index, unix second) is reachable without switching.
///
/// # Nothing is left out
///
/// Not every byte has a known meaning, so ``rawFrame`` hands over the whole
/// frame of any shape. Store it beside what you decode. After
/// ``HistorySync`` has acked a burst the strap may drop its records, and
/// ``Frame/init(_:)`` with ``init(frame:)`` reads a stored frame again, also
/// in a later version of Gosling that knows more fields.
///
/// # A note on offset 27 of the real-time record
///
/// Offset 27 of the 88-byte record is not a direct BPM byte. On this
/// strap that byte is the low half of the first PPG delta: the 24 LE-i16 deltas
/// starting at @27 reconstruct a smooth pulse waveform. The real-time
/// shape is a waveform record; see ``RealtimeRecord``.
public enum DataPacket: Equatable, Sendable {
    /// The 124-byte historical record: the per-second diary entry.
    case historical(HistoricalRecord)
    /// The 88-byte real-time record: one second of 24 Hz optical PPG.
    case realTime(RealtimeRecord)
    /// One of the two optional record shapes: the
    /// 240-byte filtered-ECG record (marker 0x11) or the 188-byte
    /// revision-22 record (marker 0x16). Not sent by default; a Dec 15
    /// finger capture carried 0x11 (all-zero samples, why is open), and a Dec 15 drain capture carried 0x16.
    case published(PublishedRecord)
    /// The 1584-byte raw-ECG record (marker 0x10): 500 electrode
    /// samples, not sent by default. Arrives fragmented on the wire (6x244 B +
    /// 120 B): reassemble with ``FrameAccumulator`` first.
    case rawEcg(RawEcgRecord)

    /// The strap's lifetime counter of recorded seconds, independent of the
    /// clock. **Not unique:** every kind of record of one second carries the
    /// same index (over 13,000 pairs of revisions 16, 17, 18, 20, 21, 22 and
    /// 26, no exception, December 2026). Now and then an index also comes back
    /// at another time, 19 times in about 15,000 historical records. To
    /// recognise a record that arrives twice, compare its kind, this index and
    /// its time together.
    public var recordIndex: UInt32 {
        switch self {
        case .historical(let r): return r.recordIndex
        case .realTime(let r): return r.recordIndex
        case .published(let r): return r.headWordA
        case .rawEcg(let r): return r.sequence
        }
    }

    /// The whole frame as the strap sent it, header and checksums included,
    /// whatever the shape. The index is the frame offset.
    ///
    /// ```swift
    /// store.add(time: packet.unixTime, raw: packet.rawFrame)
    /// ```
    public var rawFrame: [UInt8] {
        switch self {
        case .historical(let r): return r.rawFrame
        case .realTime(let r): return r.rawFrame
        case .published(let r): return r.rawFrame
        case .rawEcg(let r): return r.rawFrame
        }
    }

    /// When this second happened: unix seconds.
    public var unixTime: UInt32 {
        switch self {
        case .historical(let r): return r.unixTime
        case .realTime(let r): return r.unixTime
        case .published(let r): return r.headWordB
        case .rawEcg(let r): return r.unixTime
        }
    }

    /// When this second happened, as a `Date`, for humans.
    public var date: Date {
        Date(timeIntervalSince1970: TimeInterval(unixTime))
    }

    /// The heart rate the strap measured this second, in BPM: the raw
    /// byte historical records carry (@22). Nil for every other shape:
    /// the real-time record's byte 78 was motion, not HR, so that shape
    /// returns nil here. The two ECG records (markers 0x10 and 0x11) do have
    /// heart-rate bytes, filled only during a reading: the average at @27 and
    /// the live one at @28 (0 in 0x10), in ``RawEcgRecord/statusBytes`` and
    /// ``PublishedRecord/StatusBlock/bytes`` at index 4 and 5. They belong to
    /// the ECG reading, not to the per-second record, so this returns nil.
    public var heartRate: UInt8? {
        switch self {
        case .historical(let r): return r.heartRate
        case .realTime, .published, .rawEcg: return nil
        }
    }

    /// Parses a type-0x2F frame into its shape. Returns nil when the
    /// marker byte is none of 0x12, 0x1a, 0x11, 0x16 or 0x10, or the
    /// frame is too short for the marker it claims.
    public init?(frame: Frame) {
        let bytes = frame.raw
        guard bytes.count >= 10, bytes[8] == 0x2F else { return nil }
        switch bytes[9] {
        case 0x12:
            guard let record = HistoricalRecord(frame: frame) else { return nil }
            self = .historical(record)
        case 0x1a:
            guard let record = RealtimeRecord(frame: frame) else { return nil }
            self = .realTime(record)
        case 0x11, 0x16:
            guard let record = PublishedRecord(frame: frame) else { return nil }
            self = .published(record)
        case 0x10:
            guard let record = RawEcgRecord(frame: frame) else { return nil }
            self = .rawEcg(record)
        default:
            return nil
        }
    }
}
