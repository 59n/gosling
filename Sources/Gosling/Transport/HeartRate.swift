import Foundation

/// One Bluetooth SIG Heart Rate Measurement payload (0x2A37): the strap's
/// live bpm + R-R stream, in the standard GATT format every heart-rate
/// device speaks. The strap exposes this on its own standard service next
/// to the fd4b channels (see ``Channel/heartRateService``).
///
/// Byte layout: a flags byte, then the bpm (1 or 2 bytes per the flags),
/// then optional energy-expended and R-R fields. R-R intervals travel in
/// 1/1024-second ticks; ``parse`` converts them to milliseconds.
public enum HeartRateMeasurement {
    /// Parses one notification payload. Nil when the bytes are too short to
    /// hold the flags byte plus a bpm.
    public static func parse(_ bytes: [UInt8]) -> (bpm: Int, rrMillis: [Int])? {
        guard let flags = bytes.first else { return nil }
        let wide = flags & 0x01 != 0        // bit 0: bpm is a uint16
        let energy = flags & 0x04 != 0      // bit 2: energy expended follows the bpm
        let hasRR = flags & 0x08 != 0       // bit 3: R-R intervals follow
        var i = 1
        let bpm: Int
        if wide {
            guard bytes.count >= i + 2 else { return nil }
            bpm = Int(UInt16(bytes[i]) | (UInt16(bytes[i + 1]) << 8))
            i += 2
        } else {
            guard bytes.count >= i + 1 else { return nil }
            bpm = Int(bytes[i])
            i += 1
        }
        if energy { i += 2 }
        var rr: [Int] = []
        if hasRR {
            while i + 1 < bytes.count {
                let ticks = Int(UInt16(bytes[i]) | (UInt16(bytes[i + 1]) << 8))
                rr.append(Int((Double(ticks) * 1000.0 / 1024.0).rounded()))
                i += 2
            }
        }
        return (bpm, rr)
    }
}