import Foundation

/// The 1584-byte raw-ECG record (marker 0x10): one frame of the strap's
/// electrode waveform, before any filtering. Not part of a strap's
/// default history: the strap stores it only during an ECG reading with raw
/// save on (``Strap/setEcgRawSave(on:)``, part of
/// ``Strap/ecgStartPlan(wrist:)``), and hands it over at the next
/// ``Strap/syncHistory()``.
///
/// # What this is, and what attests it
///
/// **500 samples a second, one record a second.** Full records carry 500
/// samples and their strap timestamps step by one second, in runs of up to
/// 121 s. Checked against something outside the strap: 50 Hz mains hum in
/// the signal reads 49.98...50.02 Hz at that rate.
///
/// A Dec 15 finger-on capture carried 479 of these records, 23 with
/// waveform content. They came out of the strap's store in about 30 s,
/// which is the download speed, not the recording rate. Its longest clean
/// stretch holds 17 heartbeats at 60.9 bpm, against 57...61 from the
/// optical sensor in the same seconds; a second capture gives 58.2 against
/// 59...60. The counts-to-millivolts scale is open, but the two ECG shapes
/// are tied together: one filtered count is about 16 raw counts, see
/// ``RealtimeRawSample``. The sample packing, head layout and status block below are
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
/// 0x0b-0x0e 4     Record index (u32 LE): +1 a second, shared with the
///                 other records of that second
/// 0x0f-0x12 4     Unix seconds (u32 LE): 1797300084 in the golden
///                 capture, i.e. 15 Dec 2026 02:01 UTC
/// 0x13-0x14 2     Sub-second stamp (u16 LE, 32,768ths of a second),
///                 the same field as ``HistoricalRecord/subsecond``
/// 0x15    1       Quality grade 0-3 (issue #8), see
///                 ``signalQualityRaw``
/// 0x16    1       Status flags: bit 0 entering state 1, bit 1 in
///                 state 1, bit 2 state 1 to 2 (final), bit 3 electrode
///                 contact (debounced); issue #8, contact checked in
///                 live readings (set while held, clear once let go)
/// 0x17    1       Verdict: 0 not complete, 1 sinus, 2 unreadable,
///                 3 brady, 4 AF, 5 tachy, 6 inconclusive (issue #8;
///                 names follow the official client: decoded bytes,
///                 not diagnoses)
/// 0x18    1       Classifier state 0/1/2 (idle/running/done, issue #8)
/// 0x19    1       Progress 0-100, 255 invalid (issue #8)
/// 0x1a    1       Unreadable reasons, bits 0-3 (issue #8)
/// 0x1b    1       Average HR (issue #8)
/// 0x1c    1       Live HR, 0 in R16 (issue #8; 0 here too)
/// 0x1d-0x1e 2     Variability (u16 LE, 0xFFFF until the reading is
///                 nearly complete), see
///                 ``RealtimeRawSample/variability``
/// 0x1f      1     Reserved (0 in every frame captured)
/// 0x20-0x21 2     Sample count (u16 LE): equals the
///                 number of leading nonzero samples; the rest of the
///                 sample region is zero padding (verified: 245 on
///                 partial-buffer frames, 500 on full ones)
/// 0x22-0x5fd 1500 500 raw-ECG samples, 3 bytes each, 18-bit signed:
///                 [top][mid][low], where only the low 2 bits of the
///                 top byte belong to the sample, sign-extended from
///                 18 bits. Full scale +-131071 counts. The other 6 bits
///                 of the top byte are flags, see below
/// --- beyond this: the electrode-contact tail ---
/// 0x5fe-0x62b 46  Entry count (0, 10 or 11 here; issue #8 calls it the
///                 lead-off count), 11 I halfwords, 11 Q halfwords
///                 (i16 LE, unused slots zero) and a zero byte. Layout
///                 from issue #8, checked on our 2,369 records; they
///                 follow electrode contact, see UNKNOWNS.md
/// 0x62c-0x62f 4   Frame CRC32 (handled by ``Frame``)
/// ```
///
/// # The 6 flag bits of a sample
///
/// The upper 6 bits of each sample's first byte are not part of the value.
/// In our Dec 15 finger capture they are non-zero in 486 of 490 filled
/// samples, in three patterns: `100000` (306 samples), `110000` (176) and
/// `010000` (4). In the padding they are always zero. What they mean is open
/// (UNKNOWNS.md). ``samples`` leaves them out; read them from ``rawFrame``:
///
/// ```swift
/// let flags = (0..<500).map { record.rawFrame[0x22 + 3 * $0] >> 2 }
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

    /// The record index at frame offset 0xb, +1 a second (finger3:
    /// 4006905..4007383).
    /// The same in every kind of record of that second, so not unique: see
    /// ``DataPacket/recordIndex``.
    public let sequence: UInt32

    /// Unix seconds at frame offset 0xf. Attested: the golden capture's
    /// first frames carry 1797300084 (15 Dec 2026 02:01 UTC).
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
    /// They are two separate bytes: use ``signalQualityRaw`` and ``flags``.
    @available(*, deprecated, message: "Two separate bytes: use signalQualityRaw (0x15) and flags (0x16).")
    public var statusFlags: UInt16 {
        UInt16(signalQualityRaw) | UInt16(flags) << 8
    }

    /// The strap's own signal-quality grade for this second, verbatim (frame
    /// offset 0x15): 0 no contact, 1 new, light or restless contact, 2 arms
    /// moving, 3 held still. The same grade as
    /// ``RealtimeRawSample/signalQualityRaw``, whose live readings on an MG
    /// (2026-12-29) are where the scale was checked. 0 in records stored
    /// outside a reading.
    public let signalQualityRaw: UInt8

    /// The status flags, verbatim (frame offset 0x16): bit 0 the reading is
    /// starting, bit 1 running, bit 2 just finished, bit 3 electrode contact
    /// (see ``electrodeContact``). Bit names from issue #8. 0 in records
    /// stored outside a reading.
    public let flags: UInt8

    /// Whether the strap felt a finger on the electrodes: bit 3 of ``flags``.
    /// Checked in live readings on an MG (2026-12-29): set while the
    /// electrodes were held, clear once let go. It is only meaningful during
    /// a reading, since the flags stay 0 outside one.
    public var electrodeContact: Bool { flags & 0x08 != 0 }

    /// The status bytes at frame offsets 0x17..0x1f, verbatim: verdict,
    /// classifier state, progress, unreadable reasons, average HR, live
    /// HR, reserved. Issue #8 names them: verdicts 0 not complete,
    /// 1 sinus, 2 unreadable, 3 brady, 4 AF, 5 tachy, 6 inconclusive
    /// (the official client's names for decoded bytes, not diagnoses);
    /// classifier 0/1/2 idle/running/done; progress 0-100 with 255
    /// invalid; live HR 0 in R16. The flags byte before this block
    /// carries entering/in/final state bits and electrode contact
    /// (issue #8). All zero in our Dec 15 captures. In a reading started
    /// with ``Strap/ecgStartPlan(wrist:)`` (2026-12-29) they are filled:
    /// progress climbs to 100, the classifier state goes from 1 to 2, then
    /// average HR and variability appear, while live HR stays 0.
    public let statusBytes: [UInt8]

    /// The sample count at frame offset 0x20: how many leading samples
    /// of ``samples`` hold data. The capture verifies it equals the last nonzero sample +1
    /// (245 on frames caught mid-buffer, 500 on full ones). Samples
    /// past this count are zero padding.
    public let sampleCount: UInt16

    /// All 500 raw-ECG samples, decoded from the 3-byte 18-bit packed
    /// region at frame offsets 0x22..0x5fd. Samples at or past
    /// ``sampleCount`` are zero padding, not measurements. The 6 flag bits
    /// stored with each sample are not in here, see ``RawEcgRecord``.
    public let samples: [Int32]

    /// Everything from the entry count (0x5fe) to the last byte before the
    /// CRC32, 46 bytes, raw and in wire order: the count, 11 I halfwords,
    /// 11 Q halfwords (i16 LE) and a zero byte. The count says how many
    /// slots are used; the rest are zero. Layout from issue #8, checked on
    /// our 2,369 records. I and Q follow electrode
    /// contact (see UNKNOWNS.md).
    public var undecodedTail: [UInt8] { Array(rawFrame[0x5fe..<(rawFrame.count - 4)]) }

    /// The whole frame as the strap sent it, header and checksums included.
    ///
    /// The index is the frame offset used in this documentation. Store it
    /// beside the decoded fields: it is the only place with the flag bits of
    /// the samples, and once a burst is acked, the strap may drop the record.
    public let rawFrame: [UInt8]

    // MARK: - Parsing

    /// Parses a raw-ECG record (marker 0x10) from a reassembled frame.
    /// Returns nil when the marker is not 0x10 or the frame is shorter than
    /// the full 1584 bytes (0x630): in a shorter one the CRC32 would be read
    /// as samples. During a history sync such a frame arrives as
    /// ``HistorySync/Event/unparsedRecord(_:)``, so nothing is lost.
    public init?(frame: Frame) {
        let bytes = frame.raw
        guard bytes.count >= 10, bytes[8] == 0x2F, bytes[9] == 0x10 else {
            return nil
        }
        guard bytes.count >= 0x630 else { return nil }
        self.rawFrame = bytes
        self.frameType = bytes[8]
        self.subCommand = bytes[0xa]
        self.sequence = Frame.le32(bytes, 0xb)
        self.unixTime = Frame.le32(bytes, 0xf)
        self.subsecond = Frame.le16(bytes, 0x13)
        self.signalQualityRaw = bytes[0x15]
        self.flags = bytes[0x16]
        self.statusBytes = Array(bytes[0x17..<0x20])
        self.sampleCount = Frame.le16(bytes, 0x20)
        var samples: [Int32] = []
        samples.reserveCapacity(500)
        for i in 0..<500 {
            let off = 0x22 + 3 * i
            let v = (Int32(bytes[off] & 0x03) << 16)
                | (Int32(bytes[off + 1]) << 8)
                | Int32(bytes[off + 2])
            // 18-bit signed: bit 17 is the sign.
            samples.append(v >= 0x20_000 ? v - 0x40_000 : v)
        }
        self.samples = samples
    }

    // MARK: - Conveniences

    /// The samples that hold measurements: the first ``sampleCount``
    /// entries of ``samples`` (never more than 500). Past this, the
    /// record carries zero padding.
    public var filledSamples: [Int32] {
        Array(samples.prefix(Int(sampleCount)))
    }
}