import Foundation

/// One second of optical waveform: the 88-byte real-time record (frame
/// type 0x2F, marker 0x1a), decoded as a PPG burst.
///
/// # What this is
///
/// The rare sibling of ``HistoricalRecord``: where the historical record
/// is a per-second summary, this one carries the optical front end's raw
/// waveform for one second at 24 Hz. The Dec 14 captures carried 360 of
/// them (160 overnight); the strap sends them in bursts while the optical
/// stream is armed.
///
/// # Why it is a PPG waveform, and not a compact HR record
///
/// Frame offset 27 looks like it could be a direct BPM byte. On this strap
/// that byte is the low half of the first waveform delta: across 360
/// captured records @27 equals the historical record's heart-rate byte for
/// the same second in only a handful of them, the
/// running sum of the 24 LE-i16 deltas starting at @27 reconstructs a
/// smooth pulse waveform around the absolute code at @23, and peak
/// counting on that waveform gives 1 beat per second in 222 of 360
/// records, exactly the 24 Hz sample rate's signature.
///
/// # Shape (frame offsets)
///
/// ```
/// 8        1     Type = 0x2F
/// 9        1     Marker = 0x1a
/// 10       1     Raw byte (unpinned)
/// 11-14    4     Record index (u32 LE, lifetime counter of seconds)
/// 15-18    4     Unix seconds (u32 LE)
/// 19-20    2     Sub-second stamp (u16 LE, 32,768ths of a second)
/// 21-22    2     Burst index (u16 LE, per-burst counter)
/// 23-26    4     PPG base code (i32 LE, absolute optical ADC code)
/// 27-74    48    24 PPG deltas (i16 LE); absolute sample i+1 = base + running sum
/// 75-78    4     Motion intensity (Float32 LE, same as the historical record's @41)
/// 79-83    5     Raw bytes (unpinned; 79-80 may be the light setting,
///                see UNKNOWNS.md)
/// 84-87    4     Frame CRC32 (handled by ``Frame``)
/// ```
///
/// The middle rides through uninterpreted on the wire; the capture
/// statistics above are what identify it as a PPG burst.
public struct RealtimeRecord: Equatable, Sendable {
    // MARK: - Attested fields

    /// The strap's lifetime counter of recorded seconds, u32 LE at frame
    /// offset 11. The historical record of the same second carries the same
    /// value (``DataPacket/recordIndex``).
    public let recordIndex: UInt32

    /// When this burst happened: unix seconds, u32 LE at frame offset 15.
    public let unixTime: UInt32

    /// The sub-second part of ``unixTime``, in 32,768ths of a second, at
    /// frame offsets 19-20. Equal to ``HistoricalRecord/subsecond`` of the
    /// same second in 1,461 of 1,461 paired records. It holds still from
    /// one second to the next, which first made it look like burst state.
    public let subsecond: UInt16

    /// The burst's index: u16 LE at frame offset 21. A per-burst counter,
    /// NOT an optical channel id (values above 26 occur). Attested as raw:
    /// constant within a burst in the Dec 14 captures.
    public let burstIndex: UInt16

    /// The absolute optical ADC code the deltas are measured from: a
    /// signed i32 LE at frame offset 23, a 20-bit code in practice. It can
    /// drop below zero (30 of 1,487 records, down to -67,055): read as
    /// signed, the waveform runs on from the second before within 151
    /// counts in 29 of those 30. Attested by the
    /// waveform: the captured frame's base (378,307) is a valid
    /// absolute reading while all 24 deltas are negative, which no
    /// absolute optical reading can be. PPG has no absolute unit (it is
    /// an AC-coupled ADC count), so this ships unscaled.
    public let ppgBaseCode: Int32

    /// The 24 PPG sample deltas, i16 LE each, frame offsets 27..74.
    /// Absolute sample i+1 = ``ppgBaseCode`` + the running sum of the
    /// first i+1 deltas. AC-coupled ADC counts, no invented scale;
    /// peak-count them for beats, autocorrelate them for HR.
    public let ppgDeltas: [Int16]

    /// Motion intensity: bytes 75-78, a little-endian Float32. The same
    /// value as ``HistoricalRecord/motionIntensity`` (frame offset 41
    /// there) for the same second, identical in 840 of 840 paired records
    /// on our captures.
    public let motionIntensity: Float

    /// This record carries no heart rate. The byte formerly read as HR at
    /// offset 78 was the top byte of ``motionIntensity``.
    @available(*, deprecated, message: "This record carries no heart rate: byte 78 was the top byte of motionIntensity. Use HistoricalRecord.heartRate or the live 0x28 stream for the same second.")
    public var heartRate: UInt8? { nil }

    // MARK: - The rest, raw

    /// The whole frame as the strap sent it, header and checksums included.
    ///
    /// The index is the frame offset used in this documentation. Store it
    /// beside the decoded fields: once a burst is acked, the strap may drop
    /// the record.
    public let rawFrame: [UInt8]

    /// The byte at frame offset 10, raw, where the other stored records carry
    /// their sub-command byte. Meaning open.
    public let unknownByte10: UInt8

    /// The byte at frame offset 80, raw. Meaning open, and not padding: it is
    /// non-zero in real captures. It is not in ``undecodedTail``, but it is in
    /// ``rawFrame``.
    public let unknownByte80: UInt8

    /// The byte at frame offset 83, raw, the last one before the CRC32.
    /// Meaning open. It is not in ``undecodedTail`` either.
    public let unknownByte83: UInt8

    /// The bytes with no attested meaning, in frame order: ``subsecond`` as
    /// it arrived (@19-20, kept so stored tails keep their shape), and the raw
    /// bytes at @79, @81 and @82. Bytes 75-78 are ``motionIntensity``
    /// and are decoded, not shipped raw. Bytes @10, @80 and @83 have their own
    /// properties (``unknownByte10``, ``unknownByte80``, ``unknownByte83``),
    /// so tails stored by older versions keep the same five bytes.
    public var undecodedTail: [UInt8] {
        Array(rawFrame[19..<21])          // sub-second stamp, kept for shape
            + [rawFrame[79], rawFrame[81], rawFrame[82]]
    }

    // MARK: - Parsing

    /// Parses an 88-byte real-time record (0x2F / 0x1a) from a frame.
    /// Returns nil when the marker is not 0x1a or the frame is short.
    public init?(frame: Frame) {
        let bytes = frame.raw
        guard bytes.count >= 10, bytes[8] == 0x2F, bytes[9] == 0x1a else { return nil }
        guard bytes.count >= 19 else { return nil }           // through the timestamp
        self.recordIndex = Frame.le32(bytes, 11)
        self.unixTime = Frame.le32(bytes, 15)

        guard bytes.count >= 88 else { return nil }
        self.rawFrame = bytes
        self.burstIndex = Frame.le16(bytes, 21)
        self.subsecond = Frame.le16(bytes, 19)
        self.ppgBaseCode = Int32(bitPattern: Frame.le32(bytes, 23))
        var deltas: [Int16] = []
        for off in stride(from: 27, to: 75, by: 2) {
            deltas.append(Int16(bitPattern: Frame.le16(bytes, off)))
        }
        self.ppgDeltas = deltas
        self.motionIntensity = Float(bitPattern: Frame.le32(bytes, 75))

        self.unknownByte10 = bytes[10]
        self.unknownByte80 = bytes[80]
        self.unknownByte83 = bytes[83]
    }

    // MARK: - Conveniences

    /// When this burst happened, as a `Date`, for humans.
    public var date: Date {
        Date(timeIntervalSince1970: TimeInterval(unixTime))
    }

    /// The absolute PPG samples: ``ppgBaseCode`` plus the running sum of
    /// ``ppgDeltas``. Sample i+1 corresponds to delta i. 25 values for
    /// 24 deltas: the base code is sample 0.
    ///
    /// ```swift
    /// for sample in record.ppgSamples { plot(sample) }
    /// ```
    public var ppgSamples: [Int] {
        var samples: [Int] = [Int(ppgBaseCode)]
        var running = Int(ppgBaseCode)
        for delta in ppgDeltas {
            running += Int(delta)
            samples.append(running)
        }
        return samples
    }
}
