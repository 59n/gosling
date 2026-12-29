/// A live RAW sensor record (type 0x2B, REALTIME_RAW_DATA): the strap's high-rate waveform carrier.
///
/// # What these are
///
/// While the raw stream is armed (``Strap/armRawStream(members:)``: START_RAW_DATA
/// then the two-byte IMU selector, the hardware-verified order on 5/MG), the
/// strap floods fixed-size records carrying an i16-LE sample series. The one
/// layout decoded into fields here is the revision-17 ECG record ("R17"), observed on an MG: exactly 240 bytes, a fixed 26-byte header (sequence, strap
/// seconds, subseconds, signal quality, flags, classifier state, average and
/// live HR, variability), then up to 100 i16 samples: filtered ECG at 100
/// samples a second, one record a second.
///
/// Verified on a 75-second ECG reading on an MG (2026-12-29, started with
/// ``Strap/ecgStartPlan(wrist:)``): 76 records, no sequence gaps, strap
/// timestamps one second apart.
///
/// - Live HR stays within 2 bpm of the beats in the samples over the ten
///   seconds before it, and average HR within 1 bpm of all of them.
/// - Variability is 0xFFFF until just before the reading completes. Its
///   three values then matched the RMSSD of the last 30 seconds of beats to
///   about 1 ms.
/// - Progress ran from 0 to 100 in about 30 s, while the classifier state
///   went from 1 (running) to 2 (done).
///
/// - Signal quality (offset 21) read 0 without electrode contact, 1 with
///   contact that is new, light or restless, 2 with the arms moving, and 3
///   when held still. Progress goes back to 0 when contact is lost.
/// - The samples are the raw ECG (``RawEcgRecord``) divided by about 16
///   (15.7...15.9 between 2 and 20 Hz, coherence 1.000), filtered, and about
///   0.26 s late. The filter falls off above 35 Hz.
///
/// Two readings on one strap. The other status fields keep the names from
/// issue #8, and the counts-to-millivolts scale is open. The heart-rate, variability
/// and sample fields are read only from revision 17; on other revisions they
/// are nil or empty and the bytes stay in ``params`` (issue #1: on revision
/// 21 those offsets fall inside accelerometer data).
///
/// # Honesty
///
/// The revision byte is exposed, not assumed: only revision 17 gets heart
/// rate, variability and samples decoded here. Revision 21, the motion
/// record, has a settled layout too, but Gosling does not decode it: read
/// ``params`` with the table in `Protocol.md`. Any other revision has not
/// been seen; it exposes revision, sequence, strap seconds and the byte at
/// the signal-quality offset, and ``revision`` tells them apart.
/// The test strap's rev-21 golden frame (2026-12-14) attests that rev 21 is
/// a DIFFERENT shape, not a shifted R17: six fixed 100-element arrays behind
/// a 20-byte header. The six arrays are a 6-axis IMU's samples (three accel
/// axes + three gyro axes, in 100-sample bursts); both use the same
/// x, y, z axes, 4096 counts per g and 2000/32768 °/s per count. The 12 bytes of block metadata are pinned
/// (see `Protocol.md`, and issue #8 agrees): capacity
/// u16 (constant 100), live sample count u16 (the gyro block's varies:
/// 100 in 211 of our 216 live rev-21 records, 99 in 4, 0 in 1), then the sensor
/// id and flags bytes (accelerometer 3/0, gyroscope 5/2, the pair that
/// reads 0x0205). Full testimony in UNKNOWNS.md.
///
/// # Wire layout (revision 17; frame offsets; the inner record starts at offset 8)
///
/// ```
/// 8       1   type = 0x2B
/// 9       1   data revision (17 = the attested ECG record)
/// 10      1   header secondary
/// 11-14   4   sequence, u32 LE
/// 15-18   4   strap seconds, u32 LE (unix seconds, the strap's own clock)
/// 19-20   2   sub-second stamp, u16 LE (32,768ths of a second)
/// 21      1   signal quality
/// 22      1   flags
/// 23      1   arrhythmia check result
/// 24      1   classifier state
/// 25      1   progress
/// 26      1   unreadable mask
/// 27      1   average HR (bpm)
/// 28      1   live HR (bpm)
/// 29-30   2   variability, u16 LE (0xFFFF = unavailable)
/// 31      1   reserved
/// 32-33   2   sample count, u16 LE (<= 100)
/// 34-...  2N  samples, i16 LE each
/// ```
public struct RealtimeRawSample: Equatable, Sendable {
    /// The record's data revision: 17 is the ECG ("R17") layout decoded here,
    /// 21 the motion record (settled layout in `Protocol.md`, kept raw in
    /// ``params``). Anything else has not been seen.
    public let revision: UInt8

    /// The strap's own record sequence number, u32 LE.
    public let sequence: UInt32

    /// When this record happened, per the strap's clock: unix seconds.
    public let strapSeconds: UInt32

    /// The sub-second part of ``strapSeconds``, in 32,768ths of a second:
    /// the same stamp as ``HistoricalRecord/subsecond``, on the same
    /// hundredths grid in all 216 live revision-21 records.
    public let subsecond: UInt16

    /// Average heart rate in bpm, when the byte is in a plausible range
    /// (30-220). Nil otherwise (0 = "no reading yet" while the sensor warms).
    /// Revision 17 only; nil for other revisions.
    public let averageHR: Int?

    /// The live heart rate in bpm at the record's instant, same plausibility
    /// gate as ``averageHR``. Revision 17 only; nil for other revisions.
    public let liveHR: Int?

    /// The signal-quality byte, verbatim: 0 no contact, 1 new, light or
    /// restless contact, 2 moving, 3 steady (see the type doc for the test).
    /// Meaningful only on revision 17, the ECG layout; on revision 21 the byte
    /// at this offset is no signal quality and is kept as-is.
    public let signalQualityRaw: UInt8

    /// HRV in milliseconds, when available (0xFFFF on the wire means the
    /// strap has no reading for this record yet). It matches the RMSSD of the
    /// last 30 seconds of beats, see the type doc. Revision 17 only; nil for
    /// other revisions.
    public let variability: UInt16?

    /// The record's i16-LE sample series, signed two's complement. Zero
    /// samples are returned as zeros and never trimmed: a trailing run of
    /// zeros is evidence about the record, not padding to tidy away.
    /// Revision 17 only; empty for other revisions, including the
    /// revision-21 motion records our straps send. Store ``params`` for
    /// those; `Protocol.md` has their layout.
    public let samples: [Int16]

    /// The frame's payload bytes exactly as they arrived (everything from
    /// the type byte on, CRC trailer excluded), for dumps and re-parsing.
    public let params: [UInt8]

    /// Parses a raw realtime record from a type-0x2B ``Frame``. Returns nil
    /// when the frame is not that type or the fixed header is truncated.
    public init?(frame: Frame) {
        guard frame.kind == .realtimeRawData else { return nil }
        // The inner record starts at the type byte (frame offset 8) and ends
        // before the CRC32 trailer.
        let payloadEnd = frame.raw.count - 4
        guard payloadEnd > 8 else { return nil }
        let inner = Array(frame.raw[8..<payloadEnd])
        self.params = inner
        guard inner.count >= 26 else { return nil }
        self.revision = inner[1]
        self.sequence = Frame.le32(inner, 3)
        self.strapSeconds = Frame.le32(inner, 7)
        self.subsecond = Frame.le16(inner, 11)
        self.signalQualityRaw = inner[13]
        // The ECG fields below are decoded only on revision 17, the one
        // layout that has them. On other revisions (e.g. the rev-21 IMU records)
        // those offsets fall inside sample arrays, so reading them would
        // report accelerometer data as heart rate (issue #1).
        if inner[1] == 17 {
            self.averageHR = Self.plausibleHR(inner[19])
            self.liveHR = Self.plausibleHR(inner[20])
            let variability = Frame.le16(inner, 21)
            self.variability = variability == 0xFFFF ? nil : variability
            let count = Int(Frame.le16(inner, 24))
            var samples: [Int16] = []
            samples.reserveCapacity(min(count, 100))
            for i in 0..<min(count, 100) {
                let off = 26 + i * 2
                guard off + 1 < inner.count else { break }
                let raw = Frame.le16(inner, off)
                samples.append(Int16(bitPattern: raw))
            }
            self.samples = samples
        } else {
            self.averageHR = nil
            self.liveHR = nil
            self.variability = nil
            self.samples = []
        }
    }

    /// A plausible HR byte (30-220 bpm), nil for 0 ("warming up") and noise.
    private static func plausibleHR(_ byte: UInt8) -> Int? {
        let hr = Int(byte)
        return (30...220).contains(hr) ? hr : nil
    }
}