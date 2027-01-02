import Foundation

/// One second of banked wear: the 124-byte historical record (frame type
/// 0x2F, marker 0x12), fully decoded.
///
/// # What this is
///
/// The strap's diary entry for one second. Roughly 86,400 of these a day,
/// held in circular flash for ~20 days, handed to the app in bursts during
/// a ``HistorySync``. Every field below is attested by captures (11,656
/// historical records on Dec 14 2026, plus the Dec 15 overnight and
/// controlled tests); each field's doc comment gives the measurement.
///
/// # What is NOT here
///
/// Bytes whose meaning is open or only partly known: @10, the head byte
/// @21 (constant 0 in every captured record), @32, the cardiac/status
/// block (@33..40), the second step counter (@61..62), the status words
/// @77..78 and @80, and the marker-and-optical tail (@104..119). They ship raw as
/// ``undecodedTail`` plus the named raw fields below. Bytes @64..68 are 0
/// in all 56,727 records checked and have no field of their own. See
/// UNKNOWNS.md.
///
/// ``rawFrame`` holds every byte, those included. Store it beside the decoded
/// fields: once a burst is acked, the strap may drop the record.
public struct HistoricalRecord: Equatable, Sendable {
    // MARK: - Nested types

    /// The motion class the strap assigned to this second.
    ///
    /// Attested across all our captures: 0 in 52,390 records, 1 in 3,816
    /// and 2 in 521. From one second to the next the step counter rises by
    /// 0.02, 1.64 and 2.56 on average for the three classes, and the median
    /// ``motionIntensity`` is 0.008, 0.197 and 0.406.
    public enum Activity: UInt8, Equatable, Sendable {
        /// Not walking or running. Whether 0 means still or just
        /// unclassified is open: some of these seconds show high motion.
        case still = 0
        /// Walking.
        case walking = 1
        /// Running, going by its step rate (see above). No capture has a
        /// labelled run yet, and arms swung fast on the spot read as this
        /// too (69 of 80 seconds on an MG), so it follows the arm.
        case running = 2
    }

    /// The gravity vector: three little-endian float32s, in g.
    ///
    /// Attested: 99.4% of the Dec 14 captures' records sum to ~1 g across
    /// the three little-endian floats at offsets 45, 49 and 53, as a
    /// stationary wrist must. (Big-endian floats at @48/@52/@56 read
    /// plausible only 28% of the time, so the captures settle it: LE at
    /// 45/49/53.)
    ///
    /// Axis order: all three axes are named by the Dec 15 placement
    /// test (test strap, left wrist, each pose held still and read
    /// out of fresh still records). The frame is right-handed
    /// (x cross y = z), as the readings confirm:
    /// - `x` (offset 45) runs fore-aft, positive toward the fingers.
    ///   Attested: forearm hung vertically, fingers at the floor, still
    ///   records carry x = +0.94 g.
    /// - `y` (offset 49) runs left-right, positive toward the thumb.
    ///   Attested: thumb pointed at the ceiling, still records carry
    ///   y = +0.99 g.
    /// - `z` (offset 53) is the strap-face normal, positive toward the
    ///   skin side. Attested by the flip test: worn sensors-down,
    ///   still records carry z = +0.696 g (norm 1.006); the same wrist
    ///   flipped sensors-up carries z = -0.936 g in 96/96 still records
    ///   (norm 0.998).
    ///
    /// The test ran on the left hand. Wearer testimony: the clasp
    /// always closes to the inside, so the strap mounts flipped per
    /// hand, and it does not matter which hand carries it; the frame
    /// above is the pod's, as mounted.
    public struct Gravity: Equatable, Sendable {
        /// Fore-aft axis, in g, positive toward the fingers
        /// (attested Dec 15: +0.94 with the forearm hung, fingers down).
        public let x: Float
        /// Left-right axis, in g, positive toward the thumb
        /// (attested Dec 15: +0.99 with the thumb at the ceiling).
        public let y: Float
        /// Strap-face normal, in g, positive toward the skin side
        /// (flip-tested Dec 15: +0.70 worn sensors-down, -0.94 worn
        /// sensors-up).
        public let z: Float
    }

    /// The strap's wear and sleep state, packed into one byte (frame
    /// offset 81):
    ///
    /// ```
    /// bits 4-5  sleep stage   (0 awake, 1 still, 2 asleep, 3 up)
    /// bits 2-3  sustained walk (raw 0..3)
    /// bits 0-1  movement       (raw 0..3; bit 1 never seen set)
    /// ```
    ///
    /// The Dec 15 overnight capture attested all four against a written-down lights-out:
    /// awake/still alternate while the wearer is in bed awake (03:32 to
    /// 05:28), the strap flips to `asleep` nine minutes after lights-out
    /// and holds it for the whole ~4-hour night (16,286 records), and a
    /// 14-minute `up` blip at 09:31...09:45 matches a restless stretch.
    /// `up` does not mean out of bed: see ``Stage/up``.
    ///
    /// The low nibble was first read as on-wrist and wake quality. Issue
    /// #7 (a second strap, ~93,000 records and 11 scored nights) showed
    /// both readings were wrong, and our own 56,693 records agree; see
    /// ``sustainedWalk`` and ``movement``.
    public struct SleepState: Equatable, Sendable {
        /// What the strap decided about this second. All four values are now observed in captures and
        /// match the wearer's written-down schedule (Dec 15 overnight).
        public enum Stage: UInt8, Equatable, Sendable {
            /// Awake.
            case awake = 0
            /// Awake but still (the strap's pre-sleep state).
            case still = 1
            /// Asleep. Observed from 05:37 on the Dec 15 overnight wear
            /// (lights-out 05:28), held for the whole night. It can hold on
            /// after waking: on an MG (2026-12-30) for about 20 minutes
            /// after the wearer got up.
            case asleep = 2
            /// A break in the sleep, not proof of being out of bed.
            /// Observed as a 14-minute blip at 09:31...09:45 on the Dec 15
            /// overnight wear, and twice on an MG (2026-12-30, 18 and 14
            /// minutes) while the wearer was in bed, possibly awake for part
            /// of it: no steps, and almost no motion in the second one. The
            /// name is our first reading of it, kept so apps do not break.
            case up = 3
        }

        /// The sleep stage, or nil when bits 4-5 hold a value outside
        /// 0...3 (never observed; the enum leaves the door open).
        public let stage: Stage?

        /// Bits 0-1, raw 0...3. Bit 0 follows movement, not wear: the
        /// strap stores no record while it is off the body on a second
        /// strap, yet the bit flips constantly in history. Across our
        /// 56,693 records, seconds with bit 0 set are walking 22% of the
        /// time (4% when clear), average 0.52 on ``motionIntensity``
        /// (0.08 when clear) and carry an R-R interval 20% of the time
        /// (62% when clear). It is set on 31% of awake records and 3% of
        /// asleep ones. Some of those awake seconds show no motion, so it
        /// may be a movement or arousal flag rather than pure motion
        /// (issue #7). Bit 1 has never been seen set on either strap.
        public let movement: UInt8

        /// Bits 2-3, raw 0...3: sustained walking. Never set outside the
        /// `awake` stage (11 nights on a second strap, all of ours). On
        /// our records the walking class (``HistoricalRecord/activity``)
        /// is set on 95% of the value-3 seconds and 69% of value 2,
        /// against 5% when the bits are 0, and the step counter rises
        /// 1.76 per second with them set. What separates 1, 2 and 3 is
        /// open: our strap mostly reports 3, the second strap mostly 2
        /// (issue #7). Swinging the arms without walking sets them too, to 3
        /// for all of a 40 s test on an MG.
        public let sustainedWalk: UInt8

        /// The old name of ``movement``, from before issue #7 showed
        /// bit 0 is not a wear flag.
        @available(*, deprecated, renamed: "movement")
        public var onWrist: UInt8 { movement }

        /// The old name of ``sustainedWalk``, from before issue #7 tied
        /// these bits to walking.
        @available(*, deprecated, renamed: "sustainedWalk")
        public var wakeQuality: UInt8 { sustainedWalk }
    }

    // MARK: - Attested fields

    /// The strap's lifetime counter of recorded seconds, u32 LE at frame
    /// offset 11. It goes up by 1 a second and does not follow the clock.
    /// The same in every kind of record of that second, so not unique: see
    /// ``DataPacket/recordIndex``.
    public let recordIndex: UInt32

    /// When this second happened: unix seconds, u32 LE at frame offset 15.
    /// Attested: every capture's timestamps land in plausible wall-clock
    /// range.
    public let unixTime: UInt32

    /// The sub-second part of ``unixTime``: u16 LE at frame offsets
    /// 19-20, in 32,768ths of a second. Reported by app610 (issue #8) and
    /// confirmed on our own 56,745 stored records: values run 0...32440 in
    /// steps of 327 or 328 (32768 / 100, so the clock counts hundredths),
    /// and stay the same from one second to the next except for a drift
    /// step now and then and a rare jump of about 1638 (5 hundredths).
    ///
    /// The ECG records carry the same stamp: in all 479 seconds of our
    /// finger capture that hold more than one record shape, the raw-ECG,
    /// filtered-ECG and historical records agree.
    public let subsecond: UInt16

    /// The heart rate the strap measured this second, in BPM: the raw
    /// byte at frame offset 22. Nil when the byte is 0 (no beat detected
    /// that second: 696 of our 56,745 stored records).
    ///
    /// @22 is not an SpO2 byte: across all Dec 14 captures @22 spans 0...133 with night
    /// values 59...67 and afternoon values 57...64, never entering the
    /// 90...99 SpO2 band. It is the HR byte, and it agrees with the
    /// duplicate at @37 in 98.89% of records. The SpO2 byte lives at @82
    /// (see ``sleepSpO2``).
    public let heartRate: UInt8?

    /// RR intervals in milliseconds, LE u16 each, starting at frame
    /// offset 24: this record's ``rrIntervalCount`` beats. The classic
    /// HRV input. Attested: count at offset 23, intervals from offset 24;
    /// the captures carry 333...1998 ms values, all four
    /// slots valid whenever the count covers them (RR2 499/499 in
    /// range, RR3 22/22, RR4 2/2). A slot past the count is left out here and
    /// stays readable in ``rawFrame``. Count reached 4 on this strap; older
    /// decoders that read only two intervals drop the last two.
    public let rrIntervals: [UInt16]

    /// The RR count byte itself (frame offset 23, 0...4). Redundant with
    /// ``rrIntervals``; kept because the strap's raw count is testimony
    /// and an integrator auditing the wire wants it verbatim.
    public let rrIntervalCount: UInt8

    /// Motion intensity: a little-endian float32 at frame offset 41.
    /// Attested: in the Dec 14 captures it
    /// separates walking records (mean 0.786, n=524) from still ones
    /// (mean 0.068), range 0.0038...12.63. It follows jerk, the change in
    /// acceleration from sample to sample (corr 0.96 with the raw
    /// accelerometer over 493 s on an MG), not the size of the
    /// acceleration. The exact formula is open, see UNKNOWNS.md.
    /// The Dec 15 link-down wear adds that swings spike it (max 6.34
    /// through one arm swing) while the quiet stretch of the same walk
    /// averages 0.13, so a per-second reader sees the swing, not a
    /// smoothed step rate.
    public let motionIntensity: Float

    /// The gravity vector, three LE float32s at frame offsets 45, 49 and
    /// 53. Attested by 99.4% of capture records summing to ~1 g.
    ///
    /// The ~1 g norm only holds on a still wrist. The Dec 15 link-down
    /// wear (walking with the arm swinging, link off) measured norms of
    /// 0.398...1.313 g: during fast swings the strap's estimate carries
    /// the linear acceleration too, so an integrator should read the
    /// vector for orientation only while records are still
    /// (``motionIntensity`` near zero), and treat swung records'
    /// gravity as mixed.
    public let gravity: Gravity

    /// The motion class the strap assigned: 0 still, 1 walking, 2
    /// running. Nil when the byte holds something else (never observed); the
    /// byte itself is `rawFrame[63]`.
    public let activity: Activity?

    /// First auxiliary temperature, degrees Celsius: signed i16 at frame
    /// offset 69, divided by 10. Attested: the captures' values
    /// (22.6...37.6 °C) correlate with the skin temperature at 0.935.
    /// Which sensor feeds it is unpinned.
    public let temperatureAuxiliary1: Float

    /// Second auxiliary temperature, degrees Celsius: signed i16 at
    /// frame offset 71, divided by 10. Same attestation as
    /// ``temperatureAuxiliary1`` (correlation with skin temp 0.947).
    public let temperatureAuxiliary2: Float

    /// Skin temperature, degrees Celsius: u16 at frame offset 73,
    /// divided by 100. Attested: the captures span 22.4...36.3 °C (~30.6 worn, ~22.5 in
    /// ambient air). The unit is also checked from outside: on a second
    /// strap (issue #6), the median over each night's `asleep` records
    /// matched the nightly skin temperature the strap maker's app reports
    /// within about 0.06 °C on average over 10 nights, with no offset.
    public let skinTemperature: Float

    /// The wear and sleep state byte (frame offset 81), unpacked. See
    /// ``SleepState`` for the attestation of the packing.
    public let sleepState: SleepState

    // MARK: - Named raw fields

    /// The strap's running step counter: u16 LE at frame offsets 57-58.
    ///
    /// It counts up while the wearer walks and resets to 0 now and then,
    /// so a step total is the sum of the rises, never last minus first.
    /// In a timed walk (2026-12-16) it rose by 198 over about 200
    /// hand-counted steps and stayed flat while standing. Across all our
    /// captures (56,693 records) it reset 33 times, always to 0, most
    /// often in the second the heart rate drops to 0 as the strap comes
    /// off; issue #6 saw the same on a second strap (a drop after taking
    /// the strap off and on).
    ///
    /// It can undercount short indoor walks: 69 for 100 hand-counted steps
    /// around a room (MG, 2026-12-29). Arm swinging without steps counts.
    public let stepCounter: UInt16

    /// The step counter's old name, from before it was pinned.
    @available(*, deprecated, renamed: "stepCounter")
    public var unknownWord57: UInt16 { stepCounter }

    /// The time of one stride (two steps) in hundredths of a second: u16 LE
    /// at frame offsets 59-60. 109 means 1.09 s, or 110 steps a minute.
    ///
    /// Checked against ``stepCounter`` on a real walk (5.0 strap,
    /// 2026-12-15): over 78 windows of 20 s it is 0.997 times the measured
    /// time per two steps (middle half 0.988...1.005, corr 0.93). It keeps
    /// its last value while standing, so use it only while the step counter
    /// rises, and it starts at 100.
    public let strideCentiseconds: UInt16

    /// The stride time's old name, from before it was pinned.
    @available(*, deprecated, renamed: "strideCentiseconds")
    public var unknownWord59: UInt16 { strideCentiseconds }

    /// The optical sensor's light setting, raw: u16 LE at frame offsets 75-76.
    /// The number names one combination of LED drive and offset, in steps of
    /// 16; it is not a brightness.
    ///
    /// On an MG (2026-12-29) each value went with one green drive and one
    /// offset in the raw optical record (``OpticalRecord``) of the same
    /// second, in 513 of 513 seconds over three settings: 1792 with drive
    /// 1400 and offset 0, 2640 with 2750 and 800, 2400 with 2200 and 1600.
    /// The strap picks again when it recalibrates, often after a change of
    /// fit, but a loose and a tight strap can also read the same.
    ///
    /// The top bits are flags, seen around such a change: 0x4000, 0x8000 and
    /// 0x2000. 0x1000 may be one as well (UNKNOWNS.md). 3072 marks the one or two stale records written when the strap
    /// starts storing again after a pause: skip those. How the number encodes
    /// drive and offset is open.
    public let lightSetting: UInt16

    /// The SpO2 burst marker, raw: the byte at frame offset 79. It is 6
    /// outside a measuring burst and another value inside it: 178 on our
    /// 5.0 (all 360 burst records and no others), 98 on a second strap
    /// (issue #6), and both 2 and 98 on an MG, where it changed in the
    /// middle of a burst (2026-12-30, 540 burst records). So the value is
    /// not fixed per strap. What they share is that bit 2 (0x04) is clear.
    /// One MG record outside a burst had it clear too, so to find burst
    /// records test ``spo2Candidate`` for anything but 0. The reading
    /// itself is ``sleepSpO2``.
    public let spo2BurstMarker: UInt8

    /// The byte at frame offset 10, raw: 128, 130 or 0 in our captures
    /// (48,291, 8,089 and 347 of 56,727 records). It is 0 while the strap is
    /// running an ECG measurement, and for about 20 s after.
    ///
    /// Counted over all captures on two MGs: of 862 records with 0, 856 have
    /// a raw ECG record in the same second, one whose lead-off count (0x5fe,
    /// see ``RawEcgRecord/undecodedTail``) is 10 or 11. Stored raw records
    /// alone do not do it: 2,027 other seconds also have a raw ECG record but
    /// read 128 here, all but 4 of them idle ones with a count of 0, and so do
    /// 1,382 seconds with only raw optical or motion records. What separates
    /// 128 and 130 is open.
    public let unknownByte10: UInt8

    /// The byte at frame offset 32, raw, just past the R-R slots: 0 in 90%
    /// of our 56,727 records, otherwise mostly 128. Meaning open.
    public let unknownByte32: UInt8

    /// Cardiac flags byte (frame offset 33), raw. No capture value has been tied to a meaning yet.
    /// One measured regularity: its low bit tracks motion. On the Dec 15
    /// overnight wear, records with the bit clear average 0.01 motion
    /// units while bit-set records average 0.15...0.58 (the split holds
    /// for 91.5% of records at the 0.05 threshold). The high bits
    /// (0/32/64/96/128/160/224 observed) stay unnamed.
    public let cardiacFlags: UInt8

    /// Flags byte at frame offset 36, raw. No bit has a settled meaning,
    /// and none is a heart-rate or R-R validity flag: do not gate on it.
    ///
    /// What the bits do differs between captures (issue #8):
    ///
    /// ```
    ///                             bit 7          bit 4
    /// our strap, 50.44.1.0        never set      never set   (56,745 records)
    /// app610's MG, 50.44.1.0      never set      set in ~2%
    /// digitalerdude's public 5.0  set in ~96%    never set   (18,602 records)
    /// capture, firmware unknown
    /// ```
    ///
    /// In the public capture a clear bit 7 goes with R-R count 0 (70.3% of
    /// records against 19.8% when set). On our strap it is always clear and
    /// R-R intervals and ``heartRateAlt`` track the heart rate normally. It
    /// seems to depend on the firmware or the model; which one is open.
    public let unknownByte36: UInt8

    /// The old name of ``unknownByte36``, from when it was taken for a
    /// heart-rate quality flag. It is not one.
    @available(*, deprecated, renamed: "unknownByte36")
    public var hrQualityFlags: UInt8 { unknownByte36 }

    /// The heart-rate byte's duplicate at frame offset 37. Identical to
    /// @22 in 98.89% of the Dec 14 capture records; the strap writes the
    /// same measurement twice. Kept because the disagreements are
    /// information and auditors want both. The Dec 15 overnight wear
    /// (24,592 records with a beat) measured the relationship: identical
    /// in 64%, off by 1...2 in most of the rest (corr 0.875), and the
    /// large gaps (@22 = 67...70 with @37 = 0) all sit in awake records,
    /// consistent with the second write lagging the estimator's fill.
    public let heartRateAlt: UInt8

    /// The SpO2 byte (frame offset 82), raw: 0 while no measurement runs,
    /// a percentage in 70...100, or a status code (see ``sleepSpO2``).
    public let spo2Candidate: UInt8

    /// The blood-oxygen percentage the strap measured this second: the
    /// @82 byte when it holds a percentage (70...100), nil otherwise.
    ///
    /// The strap measures only while its sleep state is `asleep`: bursts
    /// of exactly 30 consecutive records every 20 minutes, the first one
    /// 19.6 minutes after the state turns `asleep` (both latches in our
    /// Dec 15 overnight; 8 of 10 nights on a second strap, issue #6; all
    /// three latches of a night on an MG, 1,173 s each, 2026-12-30). No
    /// awake record has ever carried a value (360 of 360 here, 8,490 of
    /// 8,490 over 13 nights there).
    ///
    /// Inside a burst, bytes outside 70...100 are status codes, not
    /// percentages: 2, 4, 8, 16, 32, 128, 136, 144, 160, 168 and the like,
    /// sometimes for a whole burst. 86 of our 360 burst bytes were such
    /// codes, and 116 of 540 on an MG; they are nil here and stay readable
    /// as ``spo2Candidate``. A percentage right beside a code can be off:
    /// one MG burst came out of a run of codes with 95, 94, 89, 82.
    ///
    /// For one number per night, average the non-nil values inside the
    /// sleep window: on the second strap that mean matched the strap
    /// maker's own nightly SpO2 figure to 0.09 points on average over
    /// 10 nights (largest error 0.27).
    public var sleepSpO2: UInt8? {
        (70...100).contains(spo2Candidate) ? spo2Candidate : nil
    }

    /// The optical baseline pair (frame offsets 106-107): the two u8
    /// channels of the optical front end's DC baseline, not a u16.
    /// Reported by app610 (issue #8). The evidence is that @107 moves while
    /// @106 stays exactly the same, which the high byte of a u16 cannot do
    /// that often:
    ///
    /// ```
    ///                             @107 moves,     both move, in
    ///                             @106 fixed      opposite directions
    /// our Dec 15 night            17.0%           6.1%   (26,720 pairs)
    /// all our records             10.0%           9.5%   (56,651 pairs)
    /// digitalerdude's public 5.0  18.9%           5.8%   (18,599 pairs)
    /// app610's MG                 ~10%            not reported
    /// ```
    ///
    /// A pair is two records one second apart. How closely the channels
    /// follow each other differs too (r = 0.92 on our night, 0.74 in the
    /// public capture).
    ///
    /// 0/0 is a strong predictor of heart rate 0, not a wear flag: 85% of
    /// our HR-0 records carry it (592 of 696) against 1.9% of records with
    /// a beat. 255 is the strap's no-reading value per channel, so both
    /// bytes ship verbatim.
    public let opticalBaseline: OpticalPair

    /// The optical amplitude pair (frame offsets 108-109): the two u8
    /// channels of the optical signal's AC amplitude. The value 128 is a
    /// "no amplitude measured" sentinel. It is always in both bytes, never
    /// one: 17,789 records of ours, 757 in digitalerdude's public 5.0
    /// capture, and the same on app610's MG (issue #8). It predicts
    /// `rrCount == 0` at a 4.8x lift on our Dec 15 night, 3.2x over all our
    /// records and 4.1x in the public capture.
    ///
    /// It follows movement. By how far ``gravity`` moved since the second
    /// before, the share of records carrying it:
    ///
    /// ```
    /// change in g    ours    ours, asleep    public capture
    /// under 0.01     11%     1.2%            1.6%
    /// 0.01...0.03    52%     28%             10%
    /// 0.03...0.1     73%     46%             56%
    /// 0.1...0.3      85%     64%             71%
    /// over 0.3       93%     90%             84%
    /// ```
    ///
    /// So the overall rate mostly says how much the wearer moved: 11.8% of
    /// our Dec 15 night, 31% of all our records, 4% of the public capture
    /// (a night), ~40% on app610's MG.
    public let opticalAmplitude: OpticalPair

    /// Two u8 optical channels that travel together (baseline or
    /// amplitude). Raw bytes; see the pair's own doc for attestation.
    public struct OpticalPair: Equatable, Sendable {
        /// First channel, raw.
        public let first: UInt8
        /// Second channel, raw.
        public let second: UInt8
    }

    /// The trailing float at frame offsets 113-116: LE float32. Purpose
    /// unknown, but it now carries measurements: over the Dec 15
    /// overnight wear (16,286 asleep records) it runs -5.286...-1.892,
    /// mean -5.116, and it climbs with heart rate almost linearly
    /// (corr(r, HR) = 0.62; binned, HR 52 rides -5.25 while HR 65 rides
    /// -4.5, about 0.02 per BPM) and, more weakly, with motion
    /// (corr = 0.33). Skin temp and aux temps barely correlate (|r| <
    /// 0.12), so it is not a temperature. The HR slope is suggestive of
    /// a log-scale rate (e^trail spans 0.006...0.15), but no formula
    /// fits, so it ships raw: zero stays indistinguishable from
    /// "unset".
    public let trailingFloat: Float

    // MARK: - The rest, raw

    /// The whole frame as the strap sent it, header and checksums included.
    ///
    /// The index is the frame offset used in this documentation, so
    /// `rawFrame[63]` is the ``activity`` byte also when it holds a value
    /// this version has no name for. It takes about 160 bytes a record:
    /// 160 MB for a million records kept in memory.
    public let rawFrame: [UInt8]

    /// The bytes with no settled meaning when this property was made, in frame
    /// order; its shape stays the same so stored tails stay readable, also
    /// where a byte has since got its own name. ``unknownByte10`` and
    /// ``unknownByte32`` are not in it. It holds the head byte (@21, constant 0 in every captured record),
    /// the cardiac/status block (@33..40), the three status words
    /// (@75..80), the SpO2 byte (@82), the step counter, stride time and
    /// second step counter (@57..62), and the whole tail (@83..119: zero padding, the
    /// constant 0x01 marker at @104, the optical pairs, the trailing
    /// float).
    ///
    /// Exposed raw so an integrator can inspect (or decode ahead of
    /// gosling) without reaching into ``Frame/raw``. What fills it in is
    /// in UNKNOWNS.md.
    public var undecodedTail: [UInt8] {
        // Frame order, contiguous runs only.
        Array(rawFrame[21..<22])          // head byte (constant 0 in captures)
            + rawFrame[33..<41]           // cardiac + status block
            + rawFrame[57..<63]           // step counter 57, stride time 59, @61
            + rawFrame[75..<120]          // status words, SpO2, padding, marker,
                                          // optical pairs, trailing float
    }

    // MARK: - Parsing

    /// Parses a 124-byte historical record (0x2F / 0x12) from a frame.
    /// Returns nil when the marker is not 0x12 or the frame is short.
    public init?(frame: Frame) {
        let bytes = frame.raw
        guard bytes.count >= 10, bytes[8] == 0x2F, bytes[9] == 0x12 else { return nil }
        guard bytes.count >= 19 else { return nil }           // through the timestamp
        self.recordIndex = Frame.le32(bytes, 11)
        self.unixTime = Frame.le32(bytes, 15)

        guard bytes.count >= 124 else { return nil }
        self.rawFrame = bytes
        self.subsecond = Frame.le16(bytes, 19)
        self.heartRate = bytes[22] == 0 ? nil : bytes[22]
        let count = Int(bytes[23])
        self.rrIntervalCount = bytes[23]
        var rrs: [UInt16] = []
        for i in 0..<min(count, 4) {
            rrs.append(Frame.le16(bytes, 24 + i * 2))
        }
        self.rrIntervals = rrs

        self.motionIntensity = Float(bitPattern: Frame.le32(bytes, 41))
        self.gravity = Gravity(
            x: Float(bitPattern: Frame.le32(bytes, 45)),
            y: Float(bitPattern: Frame.le32(bytes, 49)),
            z: Float(bitPattern: Frame.le32(bytes, 53)))
        self.activity = Activity(rawValue: bytes[63])

        self.temperatureAuxiliary1 = Float(Int16(bitPattern: Frame.le16(bytes, 69))) / 10
        self.temperatureAuxiliary2 = Float(Int16(bitPattern: Frame.le16(bytes, 71))) / 10
        self.skinTemperature = Float(Frame.le16(bytes, 73)) / 100

        let packed = bytes[81]
        self.sleepState = SleepState(
            stage: SleepState.Stage(rawValue: (packed >> 4) & 0x03),
            movement: packed & 0x03,
            sustainedWalk: (packed >> 2) & 0x03)

        self.stepCounter = Frame.le16(bytes, 57)
        self.strideCentiseconds = Frame.le16(bytes, 59)
        self.lightSetting = Frame.le16(bytes, 75)
        self.spo2BurstMarker = bytes[79]
        self.unknownByte10 = bytes[10]
        self.unknownByte32 = bytes[32]
        self.cardiacFlags = bytes[33]
        self.unknownByte36 = bytes[36]
        self.heartRateAlt = bytes[37]
        self.spo2Candidate = bytes[82]
        self.opticalBaseline = OpticalPair(first: bytes[106], second: bytes[107])
        self.opticalAmplitude = OpticalPair(first: bytes[108], second: bytes[109])
        self.trailingFloat = Float(bitPattern: Frame.le32(bytes, 113))
    }

    // MARK: - Conveniences

    /// When this second happened, as a `Date`, for humans.
    public var date: Date {
        Date(timeIntervalSince1970: TimeInterval(unixTime))
    }

    /// Heart rate derived from the first RR interval: 60000 / RR1.
    ///
    /// The strap also stores the direct BPM byte (``heartRate``); the two
    /// agree when both are present. This one survives records where the
    /// HR byte read 0 but an RR interval exists, and it is the number
    /// HRV work wants anyway (it comes from the same interval). Nil without
    /// an interval, and when the first one is 0.
    public var heartRateFromIntervals: Double? {
        guard let first = rrIntervals.first, first > 0 else { return nil }
        return 60000.0 / Double(first)
    }
}
