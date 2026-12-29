import Foundation

/// The 2,140-byte raw optical record (marker 0x14): one second of raw
/// light readings, five blocks of two optical channels with up to 50
/// samples each.
///
/// # What this is, and what attests it
///
/// The layout was reported by app610 (issue #8) and checked on 1,385 of
/// our own records at 25 samples a second, plus 225 stored during ECG
/// readings (222 at 50 a second, 3 at 25). By app610's account block 0 is green light, block 1
/// red, block 2 infrared, block 3 a dark reference and block 4 is not
/// identified; red and infrared normally fill only in short bursts
/// during sleep, and stay empty otherwise. The colours rest on one strap
/// (UNKNOWNS.md has the evidence). ``OpticalRecord/Channel/samples`` are raw detector
/// counts, not a blood-oxygen value; for that see
/// ``HistoricalRecord/sleepSpO2``.
///
/// A strap stores these only while its raw data is switched on. In Gosling
/// that is an ECG reading with ``Strap/setEcgRawSave(on:)`` on (part of
/// ``Strap/ecgStartPlan(wrist:)``): one optical record a second beside the
/// raw ECG (225 of each, 2026-12-29). ``HistorySync`` hands them over as
/// ``HistorySync/Event/unparsedRecord(_:)`` and an app decodes them with
/// ``init(frame:)``.
///
/// # Shape (frame offsets, all numbers little-endian)
///
/// ```
/// 8       1     Frame type: 0x2F (sensor data)
/// 9       1     Marker: 0x14 raw optical
/// 10      1     Rate flags: 0x81 at 25 samples/s, 0x01 reported at 50/s
/// 11-14   4     Record index (u32)
/// 15-18   4     Unix seconds (u32)
/// 19-20   2     Sub-second stamp (u16, 32,768ths of a second)
/// 21-22   2     Not described in the report (skipped)
/// 23      1     Sample rate: 25 or 50 a second
/// 24-25   2     Not described in the report (skipped)
/// 26+     5x422 Five blocks at 26, 448, 870, 1292 and 1714, each one
///               ``OpticalRecord/Block``
/// 2136-2139 4   Frame CRC32 (handled by ``Frame``)
/// ```
///
/// A block that claims samples while both of its drives are zero is a
/// dark reading (``OpticalRecord/Block/isDark``).
public struct OpticalRecord: Equatable, Sendable {
    // MARK: - Fields

    /// The rate flags byte at frame offset 10: 0x81 at 25 samples/s,
    /// 0x01 reported at 50/s.
    public let rateFlags: UInt8

    /// The record index at frame offsets 11..14 (u32 LE): the strap's
    /// lifetime counter of recorded seconds, the same in every kind of record
    /// of that second (``DataPacket/recordIndex``).
    public let recordIndex: UInt32

    /// Unix seconds at frame offsets 15..18 (u32 LE).
    public let unixTime: UInt32

    /// The sub-second stamp, u16 LE at frame offsets 19..20: the same
    /// 32,768ths-of-a-second field the historical record carries.
    public let subsecond: UInt16

    /// The sample-rate byte at frame offset 23, samples a second: 25 in 1,388
    /// of our 1,610 records and 50 in 222, all of those from ECG readings.
    public let sampleRate: UInt8

    /// The five 422-byte blocks at frame offsets 26, 448, 870, 1292 and
    /// 1714, in frame order. Always five.
    public let blocks: [Block]

    /// The whole frame as the strap sent it, header and checksums included.
    ///
    /// The index is the frame offset used in this documentation. It also
    /// holds what no field shows: bytes 21-22 and 24-25, and the sample slots
    /// past each block's count.
    public let rawFrame: [UInt8]

    // MARK: - Parsing

    /// Parses a raw optical record (marker 0x14) from a reassembled
    /// frame. Returns nil when the markers are not 0x2F/0x14, the frame
    /// is shorter than 2,140 bytes, or any block's sample count is
    /// above 50.
    public init?(frame: Frame) {
        let bytes = frame.raw
        guard bytes.count >= 2140, bytes[8] == 0x2F, bytes[9] == 0x14 else {
            return nil
        }
        self.rawFrame = bytes
        self.rateFlags = bytes[10]
        self.recordIndex = Frame.le32(bytes, 11)
        self.unixTime = Frame.le32(bytes, 15)
        self.subsecond = Frame.le16(bytes, 19)
        self.sampleRate = bytes[23]
        var blocks: [Block] = []
        blocks.reserveCapacity(5)
        for start in [26, 448, 870, 1292, 1714] {
            guard let block = Block(frame: bytes, start: start) else { return nil }
            blocks.append(block)
        }
        self.blocks = blocks
    }

    // MARK: - Block

    /// One 422-byte block: two channel configurations and up to 50
    /// samples per channel. The offsets below are inside the block;
    /// each ``Channel`` keeps only the first ``sampleCount`` of its 50
    /// sample slots.
    ///
    /// ```
    /// 0     1     Sample count as sent: how many leading samples of
    ///             each channel hold data. Above 50 rejects the record.
    /// 1     1     Channel A LED
    /// 2-3   2     Channel A drive (u16)
    /// 4     1     Channel B LED
    /// 5-6   2     Channel B drive (u16)
    /// 7     1     Channel A detector
    /// 8-11  4     Channel A range (u32)
    /// 12-13 2     Channel A offset (i16)
    /// 14    1     Channel B detector
    /// 15-18 4     Channel B range (u32)
    /// 19-20 2     Channel B offset (i16)
    /// 21-220 200  50 channel A samples (i32 LE each, 4 bytes a slot)
    /// 221-420 200 50 channel B samples (i32 LE each)
    /// 421   1     A zero byte (ignored)
    /// ```
    public struct Block: Equatable, Sendable {
        /// The sample count byte at block offset 0, as sent: the first
        /// ``sampleCount`` samples of each channel hold data, the rest
        /// are zero padding and are dropped.
        public let sampleCount: UInt8

        /// Channel A: configuration and samples from the block's first
        /// half of the sample region.
        public let a: Channel

        /// Channel B: configuration and samples from the block's second
        /// half.
        public let b: Channel

        /// A reading taken in the dark: the block claims samples but
        /// both channels' drives are zero, so no light was emitted.
        public var isDark: Bool { sampleCount > 0 && a.drive == 0 && b.drive == 0 }

        /// Decodes one block from `start`, a frame offset. Returns nil
        /// when the sample count is above 50.
        init?(frame bytes: [UInt8], start: Int) {
            guard bytes[start] <= 50 else { return nil }
            self.sampleCount = bytes[start]
            self.a = Channel(frame: bytes, start: start,
                             led: 1, drive: 2, detector: 7, range: 8, offset: 12,
                             samples: 21)
            self.b = Channel(frame: bytes, start: start,
                             led: 4, drive: 5, detector: 14, range: 15, offset: 19,
                             samples: 221)
        }
    }

    // MARK: - Channel

    /// One optical channel: its configuration bytes and the samples it
    /// sent. ``samples`` holds only the first
    /// ``OpticalRecord/Block/sampleCount`` slots; the zero padding past
    /// the count is dropped, not decoded.
    public struct Channel: Equatable, Sendable {
        /// The LED byte: which LED this channel drove.
        public let led: UInt8

        /// The drive value (u16 LE): how hard the LED was driven. Zero
        /// means no light was emitted.
        public let drive: UInt16

        /// The detector byte.
        public let detector: UInt8

        /// The range value (u32 LE).
        public let range: UInt32

        /// The offset value (i16 LE), signed.
        public let offset: Int16

        /// The channel's samples (i32 LE each), only the first
        /// ``OpticalRecord/Block/sampleCount`` of them.
        public let samples: [Int32]

        /// Decodes one channel. `start` is the block's frame offset;
        /// the other offsets are inside the block. The caller has
        /// already checked the count is at most 50 and the frame is at
        /// least 2,140 bytes, so every read below is in bounds.
        init(frame bytes: [UInt8], start: Int,
             led: Int, drive: Int, detector: Int, range: Int, offset: Int,
             samples: Int) {
            self.led = bytes[start + led]
            self.drive = Frame.le16(bytes, start + drive)
            self.detector = bytes[start + detector]
            self.range = Frame.le32(bytes, start + range)
            self.offset = Int16(bitPattern: Frame.le16(bytes, start + offset))
            let count = Int(bytes[start])
            var decoded: [Int32] = []
            decoded.reserveCapacity(count)
            for i in 0..<count {
                decoded.append(Int32(bitPattern: Frame.le32(bytes, start + samples + 4 * i)))
            }
            self.samples = decoded
        }
    }
}
