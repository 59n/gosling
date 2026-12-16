import Foundation

/// One Bluetooth SIG Heart Rate Measurement payload (0x2A37): the strap's
/// live bpm + R-R stream, in the standard GATT format every heart-rate
/// device speaks. The strap exposes this on its own standard service next
/// to the fd4b channels (see ``Channel/heartRateService``).
///
/// Byte layout: a flags byte, then the bpm (1 or 2 bytes per the flags),
/// then optional energy-expended and R-R fields. The R-R words travel as
/// MILLISECONDS, unlike the Bluetooth spec's 1/1024-second ticks: the
/// evidence is agreement with another open client (NOOP's `Whoop5RR`,
/// whose raw interval words match the type-40 history records on this
/// same characteristic, proven milliseconds across 71,464 CRC-checked
/// frames on 19 captures), and Gosling only talks to 5.0/MG straps, which
/// send milliseconds on 0x2A37.
public enum HeartRateMeasurement {
    /// Parses one notification payload. Nil when the bytes are too short to
    /// hold the flags byte plus a bpm.
    public static func parse(_ bytes: [UInt8]) -> (bpm: Int, rrMillis: [Int])? {
        guard let flags = bytes.first else { return nil }
        // Spec flag layout: bit 0 is the value format, bits 1-2 are sensor
        // contact, bit 3 (0x08) is energy expended, bit 4 (0x10) is R-R
        // present. (Gosling read energy and R-R one bit low, which dropped
        // every R-R interval with the strap's usual flags: issue #4.)
        let wide = flags & 0x01 != 0        // bit 0: bpm is a uint16
        let energy = flags & 0x08 != 0      // bit 3: energy expended follows the bpm
        let hasRR = flags & 0x10 != 0       // bit 4: R-R intervals follow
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
            // Milliseconds already: no 1024-tick conversion (see the type
            // doc for the evidence).
            while i + 1 < bytes.count {
                let ms = Int(UInt16(bytes[i]) | (UInt16(bytes[i + 1]) << 8))
                rr.append(ms)
                i += 2
            }
        }
        return (bpm, rr)
    }
}