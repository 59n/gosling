import Foundation

/// The 1584-byte raw-ECG record (marker 0x10): one frame of the strap's
/// electrode waveform, before any filtering. Not part of a strap's
/// default stream; Gosling decodes it when it arrives and does not turn
/// it on.
///
/// # What this is, and what attests it
///
/// A Dec 15 finger-on capture carried 479 of these frames in 30 s (~16
/// frames/s), 23 with waveform content: a smooth baseline oscillating
/// between roughly -950 and -1484 counts, no QRS spikes (weak finger
/// contact). The sample packing, head layout and status block below are
/// attested by those golden bytes (a synthetic twin ships as
/// `synthetic-ecg`).
///
/// # Shape (frame offsets)
///
/// ```
/// 0x00-0x07 8     Transport header (handled by ``Frame``)
/// 0x08      1     Frame type: 0x2F (sensor data)
/// 0x09      1     Marker: 0x10 raw ECG
/// 0x0a      1     Sub-command byte (0x03 and 0x83 observed on the
///                 wire)
/// 0x0b-0x0e 4     Sequence (u32 LE): +1 per frame, verified monotonic
///                 across a whole capture
/// 0x0f-0x12 4     Unix seconds (u32 LE): 1797300084 in the golden
///                 capture, i.e. Dec 14 2026 evening
/// 0x13-0x14 2     Sub-second stamp (u16 LE, 32,768ths of a second),
///                 the same field as ``HistoricalRecord/subsecond``
/// 0x15    1       Quality grade 0-3 (issue #8; our capture only ever
///                 shows the idle 0)
/// 0x16    1       Status flags: bit 0 entering state 1, bit 1 in
///                 state 1, bit 2 state 1 to 2 (final), bit 3 electrode
///                 contact (debounced); issue #8, unverified here
/// 0x17    1       Verdict: 0 not complete, 1 sinus, 2 unreadable,
///                 3 brady, 4 AF, 5 tachy, 6 inconclusive (issue #8;
///                 names follow the official client: decoded bytes,
///                 not diagnoses)
/// 0x18    1       Classifier state 0/1/2 (idle/running/done, issue #8)
/// 0x19    1       Progress 0-100, 255 invalid (issue #8)
/// 0x1a    1       Unreadable reasons, bits 0-3 (issue #8)
/// 0x1b    1       Average HR (issue #8)
/// 0x1c    1       Live HR, 0 in R16 (issue #8; 0 here too)
/// 0x1d-0x1f 3     Reserved (0 in every frame captured)
/// 0x20-0x21 2     Sample count (u16 LE): equals the
///                 number of leading nonzero samples; the rest of the
///                 sample region is zero padding (verified: 245 on
///                 partial-buffer frames, 500 on full ones)
/// 0x22-0x5fd 1500 500 raw-ECG samples, 3 bytes each, 18-bit signed:
///                 [top-2-bits][mid][low], sign-extended from 18 bits.
///                 Full scale +-131071 counts.
/// --- beyond this: the unattested tail ---
/// 0x5fe-0x62b 46  Entry count (0, 10 or 11 here; issue #8 calls it the
///                 lead-off count), 11 I halfwords, 11 Q halfwords
///                 (i16 LE, unused slots zero) and a zero byte. Layout
///                 from issue #8, checked on our 2,369 records; what the
///                 I and Q stream measures is open
/// 0x62c-0x62f 4   Frame CRC32 (handled by ``Frame``)
/// ```
///
/// # On the wire
///
/// 1584 bytes exceed one BLE notification, so the strap splits the frame
/// into 6x244-byte fragments plus a 120-byte tail. Accumulate before
/// parsing (``FrameAccumulator`` does this); the golden fixture stores
/// the reassembled frame and notes the fragmentation.
public struct RawEcgRecord: Equatable, Sendable {
    // MARK: - Attested fields

    /// The type byte at frame offset 8, verbatim. 0x2F on the wire.
    public let frameType: UInt8

    /// The sub-command byte at frame offset 0xa, verbatim. 0x03 and 0x83 both observed; meaning
    /// unpinned.
    public let subCommand: UInt8

    /// The sequence counter at frame offset 0xb: +1 per frame, verified
    /// monotonic across a whole capture (finger3: 4006905..4007383).
    public let sequence: UInt32

    /// Unix seconds at frame offset 0xf. Attested: the golden capture's
    /// first frames carry 1797300084 (Dec 14 2026 evening, strap time).
    public let unixTime: UInt32

    /// The sub-second stamp, u16 LE at frame offset 0x13: the same
    /// 32,768ths-of-a-second field the historical record carries
    /// (``HistoricalRecord/subsecond``), and equal to it in every second
    /// of our finger capture that holds both.
    public let subsecond: UInt16

    /// The sub-second stamp's old name, from before it was pinned.
    @available(*, deprecated, renamed: "subsecond")
    public var headWordC: UInt16 { subsecond }

    /// The u16 over frame offsets 0x15..0x16 (the grade byte and the
    /// status-flags byte, little-endian), kept for source compatibility.
    /// Issue #8 names the two bytes separately; see ``statusBytes`` for
    /// the rest of the block.
    @available(*, deprecated, message: "the head splits into a grade byte (0x15) and a flags byte (0x16); they are attested only as defaults here")
    public var statusFlags: UInt16 {
        UInt16(gradeByte) | UInt16(flagsByte) << 8
    }

    /// The quality-grade byte at frame offset 0x15 (issue #8: 0-3;
    /// only the idle 0 captured here). Private until a capture attests
    /// the scale; ``statusFlags`` keeps the byte reachable.
    private let gradeByte: UInt8

    /// The status-flags byte at frame offset 0x16 (issue #8: entering /
    /// in state 1, final, electrode contact bits). Private until
    /// attested; ``statusFlags`` keeps the byte reachable.
    private let flagsByte: UInt8

    /// The status bytes at frame offsets 0x17..0x1f, verbatim: verdict,
    /// classifier state, progress, unreadable reasons, average HR, live
    /// HR, reserved. Issue #8 names them: verdicts 0 not complete,
    /// 1 sinus, 2 unreadable, 3 brady, 4 AF, 5 tachy, 6 inconclusive
    /// (the official client's names for decoded bytes, not diagnoses);
    /// classifier 0/1/2 idle/running/done; progress 0-100 with 255
    /// invalid; live HR 0 in R16. The flags byte before this block
    /// carries entering/in/final state bits and electrode contact
    /// (issue #8). Our capture never left the idle defaults (all zero,
    /// verdict "not complete"), so the names rest on issue #8's
    /// report, not on our captures.
    public let statusBytes: [UInt8]

    /// The sample count at frame offset 0x20: how many leading samples
    /// of ``samples`` hold data. The capture verifies it equals the last nonzero sample +1
    /// (245 on frames caught mid-buffer, 500 on full ones). Samples
    /// past this count are zero padding.
    public let sampleCount: UInt16

    /// All 500 raw-ECG samples, decoded from the 3-byte 18-bit packed
    /// region at frame offsets 0x22..0x5fd. Samples at or past
    /// ``sampleCount`` are zero padding, not measurements.
    public let samples: [Int32]

    /// Everything from the entry count (0x5fe) to the last byte before the
    /// CRC32, 46 bytes, raw and in wire order: the count, 11 I halfwords,
    /// 11 Q halfwords (i16 LE) and a zero byte. The count says how many
    /// slots are used; the rest are zero. Layout from issue #8, checked on
    /// our 2,369 records. What the I and Q stream measures is open.
    public let undecodedTail: [UInt8]

    // MARK: - Parsing

    /// Parses a raw-ECG record (marker 0x10) from a reassembled frame.
    /// Returns nil when the marker is not 0x10 or the frame ends before the
    /// sample count (0x22 bytes). The full shape is 1584 bytes (0x630); a
    /// shorter frame gives the samples it holds and an empty tail.
    public init?(frame: Frame) {
        let bytes = frame.raw
        guard bytes.count >= 10, bytes[8] == 0x2F, bytes[9] == 0x10 else {
            return nil
        }
        guard bytes.count >= 0x22 else { return nil }           // through sample count
        self.frameType = bytes[8]
        self.subCommand = bytes[0xa]
        self.sequence = Frame.le32(bytes, 0xb)
        self.unixTime = Frame.le32(bytes, 0xf)
        self.subsecond = Frame.le16(bytes, 0x13)
        self.gradeByte = bytes[0x15]
        self.flagsByte = bytes[0x16]
        self.statusBytes = Array(bytes[0x17..<0x20])
        self.sampleCount = Frame.le16(bytes, 0x20)
        var samples: [Int32] = []
        samples.reserveCapacity(500)
        for i in 0..<500 {
            let off = 0x22 + 3 * i
            // Only decode when the full sample region is present; short
            // frames (mid-reassembly misuse) yield what exists.
            guard off + 2 < bytes.count - 3 else { break }
            let v = (Int32(bytes[off] & 0x03) << 16)
                | (Int32(bytes[off + 1]) << 8)
                | Int32(bytes[off + 2])
            // 18-bit signed: bit 17 is the sign.
            samples.append(v >= 0x20_000 ? v - 0x40_000 : v)
        }
        self.samples = samples
        // The tail runs to the CRC32's first byte.
        let tailEnd = bytes.count - 4
        self.undecodedTail = tailEnd > 0x5fe
            ? Array(bytes[0x5fe..<tailEnd])
            : []
    }

    // MARK: - Conveniences

    /// The samples that hold measurements: the first ``sampleCount``
    /// entries of ``samples`` (clamped to what decoded). Past this, the
    /// record carries zero padding.
    public var filledSamples: [Int32] {
        Array(samples.prefix(Int(sampleCount)))
    }
}