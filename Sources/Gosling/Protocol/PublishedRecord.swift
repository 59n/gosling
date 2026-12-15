import Foundation

/// Two optional record shapes: the 240-byte filtered-ECG record
/// (marker 0x11) and the 188-byte revision-22 record (marker 0x16).
///
/// # What this is, and what attests it
///
/// Neither shape is part of a strap's default history stream; a strap
/// in its default configuration sends neither. Gosling decodes them
/// when they arrive and does not turn them on.
///
/// Marker 0x11 has golden bytes: the Dec 15 finger-on capture (fixture
/// `ecg-finger3`) carried 479 of them in 30 s, every frame's samples
/// zero (the filter output needs detected beats; the finger contact was
/// too weak for any). The head fields below are verified against those
/// bytes: headWordA is a per-frame sequence counter (+1 per frame,
/// monotonic across a whole capture) and headWordB is unix seconds.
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
/// 0x13-0x14 2    Head word C (u16 LE)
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
/// verify it for both shapes: headWordA counts records (+1 each,
/// monotonic), headWordB is unix seconds. For marker 0x11 the capture
/// is the finger-on one (1797300084, Dec 14 2026 evening); for marker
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
/// 0x1b-0x4a 48   24 i16 LE samples, varying frame to frame. Possibly
///                ECG samples; unattested.
/// 0x4b-0x4c 2    i16 = -32768 in every frame: a sentinel.
/// 0x4d-0x7c 48   zero in every frame.
/// 0x7d-0x80 4    Two u8s plus a u16: @0x7d in {0, 4, 128, 132},
///                @0x7e in {0, 32, 33, 96, 97, 113}, u16 @0x7f
///                0..33,447. Status-like; unattested.
/// 0x81-0x84 4    f32 LE, 0.006..0.335, always positive. Unattested.
/// 0x85-0x90 12   Three f32 LEs whose vector norm is 0.885..1.076 in
///                all 309 frames: an accelerometer-like triple in g
///                (@0x85 always negative, -0.901..-0.046; @0x89
///                spans zero, -0.691..0.539; @0x8d 0.295..1.061). The
///                axes are unnamed, so the fields stay raw.
/// 0x91-0x94 4    u16 @0x91 = 176 in 297 frames, 0 in 12; u16 @0x93
///                = 0 always. Near-constant; unattested.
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
    /// @0x20). All zero in the Dec 15 golden capture (no beats detected); meaning
    /// otherwise unpinned.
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
    /// markers by the Dec 15 captures: a per-record sequence counter,
    /// +1 per frame, monotonic across a whole capture.
    public let headWordA: UInt32

    /// Head word B, u32 LE at frame offset 0xf. Verified for both
    /// markers by the Dec 15 captures: unix seconds, stepping +1 per
    /// record while the strap streams a second-by-second history.
    public let headWordB: UInt32

    /// Head word C, u16 LE at frame offset 0x13. No analogue in the
    /// proven heads; meaning unknown.
    public let headWordC: UInt16

    /// The filtered-ECG status block, nil for ``Marker/revision22``.
    public let statusBlock: StatusBlock?

    /// The record's body: 200 bytes for ``Marker/filteredEcg`` (100
    /// filtered-ECG samples, see ``filteredEcgSamples``), 163 bytes
    /// for ``Marker/revision22`` (the Dec 15 drain pins its stable and varying fields, see the
    /// type doc's blob layout table).
    public let blob: [UInt8]

    // MARK: - Parsing

    /// Parses a published record (marker 0x11 or 0x16) from a frame.
    /// The parse accepts type byte 0x2F or 0x2B and keeps it verbatim. Returns nil when the marker
    /// is neither 0x11 nor 0x16, or the frame is too short for the
    /// marker it claims.
    public init?(frame: Frame) {
        let bytes = frame.raw
        guard bytes.count >= 10,
              let marker = Marker(rawValue: bytes[9]) else { return nil }
        guard bytes.count >= 21 else { return nil }           // through head word C
        self.marker = marker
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
            self.blob = Array(bytes[0x22..<0xea])
        case .revision22:
            guard bytes.count >= 188 else { return nil }
            self.statusBlock = nil
            self.blob = Array(bytes[0x15..<0xb8])
        }
    }

    // MARK: - Conveniences

    /// The 100 filtered-ECG samples as i16 LE, nil for
    /// ``Marker/revision22``. Attested shape: 200 bytes at @0x22 in
    /// every captured frame.
    public var filteredEcgSamples: [Int16]? {
        guard marker == .filteredEcg else { return nil }
        var samples: [Int16] = []
        for off in stride(from: 0, to: blob.count - 1, by: 2) {
            let v = UInt16(blob[off]) | UInt16(blob[off + 1]) << 8
            samples.append(Int16(bitPattern: v))
        }
        return samples
    }
}