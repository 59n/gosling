import Foundation

/// Two optional record shapes: the 240-byte filtered-ECG record
/// (marker 0x11) and the 188-byte revision-22 record (marker 0x16).
///
/// # What this is, and what attests it
///
/// Neither shape is part of a strap's default history stream. Filtered ECG
/// is switched on by an ECG reading (``Strap/ecgStartPlan(wrist:)``, whose
/// ``Strap/setEcgFiltered(on:)`` is the gate) and then arrives live, as type
/// 0x2B; that reading's raw save stores raw ECG, optical and motion records,
/// but none of this shape. Revision 22 needs a strap setting that Gosling
/// never writes.
///
/// Marker 0x11 has golden bytes: the Dec 15 finger-on capture (fixture
/// `ecg-finger3`) carried 479 of them, every frame's samples zero, although
/// the raw-ECG records of the same seconds do hold heartbeats. Why is open;
/// a reading on 2026-12-29 stored raw-ECG records but none of these.
/// Sent live (type 0x2B) during an ECG reading, the samples are filled: 100
/// a second, one record a second (2026-12-29, see ``RealtimeRawSample``).
/// The head fields below are verified against those
/// bytes: headWordA is the record index (+1 a second, shared with the other
/// records of that second) and headWordB is unix seconds.
/// Marker 0x16 has golden bytes too: a Dec 15 history drain (fixture
/// `r22-records-20261215`) carried 309 of them, one per second beside
/// the 0x12 records. Its head fields are verified against those bytes
/// as well.
///
/// # Shape (frame offsets)
///
/// Both shapes share a head; the marker byte picks the tail:
///
/// ```
/// 8        1     Frame type (0x2F or 0x2B)
/// 9        1     Marker: 0x11 filtered ECG, 0x16 revision 22
/// 0xa      1     Sub-command byte
/// 0xb-0xe  4     Head word A (u32 LE)
/// 0xf-0x12 4     Head word B (u32 LE)
/// 0x13-0x14 2    Head word C (u16 LE): the sub-second stamp
/// --- marker 0x11 (filtered ECG, 240-byte frame) ---
/// 0x15-0x16 2    Status word (u16 LE)
/// 0x17-0x1f 9    Status bytes
/// 0x20-0x21 2    Leading word (u16 LE)
/// 0x22-0xe9 200  100 filtered-ECG samples (i16 LE)
/// 0xea-0xeb 2    Zero padding to a 4-byte frame boundary (zero in
///                every captured frame)
/// 0xec-0xef 4    Frame CRC32 (handled by ``Frame``)
/// --- marker 0x16 (revision 22, 188-byte frame) ---
/// 0x15-0xb7 163  Sensor blob (see the blob section below)
/// 0xb8-0xbb 4    Frame CRC32 (handled by ``Frame``)
/// ```
///
/// The head's layout matches ``HistoricalRecord``/``RealtimeRecord``'s
/// proven head exactly (u32 at 11, u32 at 15), and the Dec 15 captures
/// verify it for both shapes: headWordA is the record
/// index (+1 a second), headWordB is unix seconds. For marker 0x11 the capture
/// is the finger-on one (1797300084, 15 Dec 2026 02:01 UTC); for marker
/// 0x16 the drain one (1797341352, Dec 15 2026 13:29:12 UTC).
///
/// # The revision-22 blob (offsets 0x15..0xb7)
///
/// The Dec 15 drain (309 frames) pins what is stable and what moves:
///
/// ```
/// 0x15-0x16 2    u16 = 4 in all 309 frames. Possibly a revision
///                word; it stays an observation.
/// 0x17-0x1a 4    u32 LE, varies 60,399..524,287, non-monotonic. No
///                testimony; stays raw.
/// 0x1b-0x4a 48   24 i16 LE samples, varying frame to frame.
///                Meaning open.
/// 0x4b-0x4c 2    i16 = -32768 in every frame: a sentinel.
/// 0x4d-0x7c 48   zero in every frame.
/// 0x7d-0x80 4    Two u8s plus a u16: @0x7d in {0, 4, 128, 132},
///                @0x7e in {0, 32, 33, 96, 97, 113}, u16 @0x7f
///                0..33,447. Status-like; unattested.
/// 0x81-0x84 4    f32 LE, motion intensity: identical to
///                ``HistoricalRecord/motionIntensity`` of the same
///                second in 474 of 474 paired records.
/// 0x85-0x90 12   Three f32 LEs: the gravity vector x, y, z in g,
///                identical to ``HistoricalRecord/gravity`` of the
///                same second in 474 of 474 paired records.
/// 0x91-0x92 2    u16, the light setting: identical to
///                ``HistoricalRecord/lightSetting`` of the same second
///                in 466 of 466 paired records (two captures,
///                2026-12-15), see ``lightSetting``.
/// 0x93-0x94 2    u16, 0 in 448 records and 12 in 19. Meaning open.
/// 0x95-0xa2 14   Small varying fields: @0x95 is 6 (308 frames) or 2
///                (1), @0x97 toggles 0/1, u24 @0x99 is 0 in most
///                frames and otherwise varies (e.g. 11,273,133
///                stepping down by 1, or small counts like 111), and
///                @0x9d..0xa2 hold small u16/u8 pairs that are zero
///                in the early frames. No testimony; stays raw.
/// 0xa3-0xb7 21   zero in every frame.
/// ```
public struct PublishedRecord: Equatable, Sendable {
    /// Which publisher wrote the record: the marker byte at frame
    /// offset 9.
    public enum Marker: UInt8, Equatable, Sendable {
        /// The 240-byte filtered-ECG record. Golden bytes from a
        /// finger-on capture (479 frames, all samples zero).
        case filteredEcg = 0x11
        /// The 188-byte revision-22 record. Golden bytes in fixture
        /// `r22-records-20261215` (309 frames in the full drain).
        case revision22 = 0x16
    }

    /// The filtered-ECG record's status block (@0x15, @0x17..0x1f,
    /// @0x20). All zero in the Dec 15 golden capture. In a live reading it
    /// is filled; ``RealtimeRawSample`` has the field layout.
    public struct StatusBlock: Equatable, Sendable {
        /// The u16 at frame offset 0x15.
        public let flags: UInt16
        /// The 9 bytes at frame offsets 0x17..0x1f.
        public let bytes: [UInt8]
        /// The u16 at frame offset 0x20.
        public let leadingWord: UInt16
    }

    // MARK: - Attested fields

    /// Which publisher wrote this record (frame offset 9).
    public let marker: Marker

    /// The type byte at offset 8, verbatim. Captures carry 0x2F; 0x2B
    /// is accepted too, as for the other record shapes.
    public let frameType: UInt8

    /// The sub-command byte at offset 0xa, verbatim.
    public let subCommand: UInt8

    /// Head word A, u32 LE at frame offset 0xb. Verified for both
    /// markers by the Dec 15 captures: the record index, +1 a second.
    /// The same in every kind of record of that second, so not unique: see
    /// ``DataPacket/recordIndex``.
    public let headWordA: UInt32

    /// Head word B, u32 LE at frame offset 0xf. Verified for both
    /// markers by the Dec 15 captures: unix seconds, stepping +1 per
    /// record while the strap streams a second-by-second history.
    public let headWordB: UInt32

    /// Head word C, u16 LE at frame offset 0x13: the sub-second stamp, see
    /// ``subsecond``.
    public let headWordC: UInt16

    /// The filtered-ECG status block, nil for ``Marker/revision22``.
    public let statusBlock: StatusBlock?

    /// The record's body: 200 bytes for ``Marker/filteredEcg`` (100
    /// filtered-ECG samples, see ``filteredEcgSamples``), 163 bytes
    /// for ``Marker/revision22`` (the Dec 15 drain pins its stable and varying fields, see the
    /// type doc's blob layout table).
    public var blob: [UInt8] {
        Array(marker == .filteredEcg ? rawFrame[0x22..<0xea] : rawFrame[0x15..<0xb8])
    }

    /// The whole frame as the strap sent it, header and checksums included.
    ///
    /// The index is the frame offset used in this documentation. It also
    /// holds what no field shows, such as the padding at 0xea and 0xeb. Store
    /// it beside the decoded fields: once a burst is acked, the strap may
    /// drop the record.
    public let rawFrame: [UInt8]

    // MARK: - Parsing

    /// Parses a published record (marker 0x11 or 0x16) from a frame.
    /// The parse accepts type byte 0x2F or 0x2B and keeps it verbatim.
    /// Returns nil for any other type byte, when the marker is neither 0x11 nor 0x16, or the frame is too short for the
    /// marker it claims.
    public init?(frame: Frame) {
        let bytes = frame.raw
        guard bytes.count >= 10, bytes[8] == 0x2F || bytes[8] == 0x2B,
              let marker = Marker(rawValue: bytes[9]) else { return nil }
        guard bytes.count >= 21 else { return nil }           // through head word C
        self.marker = marker
        self.rawFrame = bytes
        self.frameType = bytes[8]
        self.subCommand = bytes[0xa]
        self.headWordA = Frame.le32(bytes, 0xb)
        self.headWordB = Frame.le32(bytes, 0xf)
        self.headWordC = Frame.le16(bytes, 0x13)

        switch marker {
        case .filteredEcg:
            guard bytes.count >= 240 else { return nil }
            self.statusBlock = StatusBlock(
                flags: Frame.le16(bytes, 0x15),
                bytes: Array(bytes[0x17..<0x20]),
                leadingWord: Frame.le16(bytes, 0x20))
        case .revision22:
            guard bytes.count >= 188 else { return nil }
            self.statusBlock = nil
        }
    }

    // MARK: - Conveniences

    /// The sub-second part of ``headWordB``, in 32,768ths of a second: the
    /// same stamp as ``HistoricalRecord/subsecond``. Equal to the
    /// historical record's for the same second in 474 of 474 revision-22
    /// pairs and 2,337 of 2,349 filtered-ECG pairs.
    public var subsecond: UInt16 { headWordC }

    /// Motion intensity (f32 LE at frame offset 0x81), nil for
    /// ``Marker/filteredEcg``. Identical to
    /// ``HistoricalRecord/motionIntensity`` of the same second in 474 of
    /// 474 paired records.
    public var motionIntensity: Float? {
        guard marker == .revision22 else { return nil }
        return Float(bitPattern: Frame.le32(rawFrame, 0x81))
    }

    /// The gravity vector (three f32 LE at frame offset 0x85), nil for
    /// ``Marker/filteredEcg``. Identical to ``HistoricalRecord/gravity`` of
    /// the same second in 474 of 474 paired records.
    public var gravity: HistoricalRecord.Gravity? {
        guard marker == .revision22 else { return nil }
        return HistoricalRecord.Gravity(
            x: Float(bitPattern: Frame.le32(rawFrame, 0x85)),
            y: Float(bitPattern: Frame.le32(rawFrame, 0x89)),
            z: Float(bitPattern: Frame.le32(rawFrame, 0x8d)))
    }

    /// The optical sensor's light setting (u16 LE at frame offset 0x91), nil
    /// for ``Marker/filteredEcg``. The same value as
    /// ``HistoricalRecord/lightSetting``, which explains it: identical for
    /// the same second in 466 of 466 paired records (308 and 158, two
    /// captures, 2026-12-15). Values seen: 1968, 1792, 1632, 3072, 6064,
    /// 9824, 10160 and 42928. An older note here said 176: that was the low
    /// byte of 1968 (0x07B0) read on its own.
    public var lightSetting: UInt16? {
        guard marker == .revision22 else { return nil }
        return Frame.le16(rawFrame, 0x91)
    }

    /// The 100 filtered-ECG samples as i16 LE, nil for
    /// ``Marker/revision22``. Attested shape: 200 bytes at @0x22 in
    /// every captured frame.
    public var filteredEcgSamples: [Int16]? {
        guard marker == .filteredEcg else { return nil }
        return (0..<100).map { Int16(bitPattern: Frame.le16(rawFrame, 0x22 + 2 * $0)) }
    }
}