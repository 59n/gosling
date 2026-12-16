/// Stitch BLE notification fragments into complete frames.
///
/// A frame longer than the ATT MTU arrives as several notifications (the raw
/// stream's ~1.2 KB type-0x2B records span five 244-byte writes at MTU 247).
/// The parser cannot read any of them alone, so each characteristic feeds its
/// notifications into one accumulator and only whole frames are emitted.
/// One accumulator per channel, so interleaved notifications on different characteristics
/// can never splice into each other.
public struct FrameAccumulator {
    /// The reassembly ceiling on a declared frame total (8 KB): anything larger is a corrupt or misaligned length, so drop the
    /// SOF and resync instead of waiting for bytes that cannot come.
    public static let maxFrameBytes = 8192

    /// Bytes received but not yet a complete frame.
    public private(set) var pending: [UInt8] = []

    /// An empty accumulator. Keep one per characteristic, so fragments
    /// from different characteristics never mix.
    public init() {}

    /// Append one notification's bytes; return every frame now complete.
    /// Incomplete tails stay in ``pending`` until their remaining bytes
    /// arrive. A byte run that cannot start a frame (no SOF at its head, or a
    /// declared total above the ceiling) is dropped with a resync on the next
    /// 0xAA.
    public mutating func consume(_ data: some Sequence<UInt8>) -> [[UInt8]] {
        pending.append(contentsOf: data)
        var frames: [[UInt8]] = []
        var consumed = 0
        while pending.count - consumed >= 4 {
            let at = pending.startIndex + consumed
            // Only a 0xAA at the buffer head can start a frame: resync past
            // anything else (payload data, or a desynced stream).
            guard pending[at] == Frame.startOfFrame else {
                consumed += 1
                continue
            }
            // Fewer than 8 bytes: the header CRC cannot be checked yet. Wait.
            if pending.count - consumed < 8 { break }
            // The header CRC covers the length field itself, so it decides
            // WITHOUT new protocol knowledge whether this 0xAA is a real frame
            // start or a payload byte the stream desynced onto. A false SOF
            // with a plausible length would otherwise stall the accumulator
            // waiting for bytes that never come.
            let crc = Frame.crc16Modbus(Array(pending[at ..< at + 6]))
            let stored = Int(pending[at + 6]) | (Int(pending[at + 7]) << 8)
            guard crc == stored else {
                consumed += 1
                continue
            }
            let declared = Int(pending[at + 2]) | (Int(pending[at + 3]) << 8)
            let total = declared + 8
            guard total > 8, total <= Self.maxFrameBytes else {
                // Garbage or impossibly large declared length: drop this SOF
                // and resync on the next one.
                consumed += 1
                continue
            }
            if pending.count - consumed < total { break } // wait for the tail
            frames.append(Array(pending[at ..< at + total]))
            consumed += total
        }
        if consumed == pending.count {
            pending = []
        } else if consumed > 0 {
            pending = Array(pending.dropFirst(consumed))
        }
        return frames
    }
}
