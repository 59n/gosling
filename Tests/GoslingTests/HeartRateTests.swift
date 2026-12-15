import XCTest
@testable import Gosling

final class HeartRateTests: XCTestCase {
    /// The common case: 8-bit bpm, no energy, no R-R.
    func testParsesEightBitBpm() {
        let (bpm, rr) = HeartRateMeasurement.parse([0x00, 62])!
        XCTAssertEqual(bpm, 62)
        XCTAssertEqual(rr, [])
    }

    /// Bit 0 set: the bpm is a little-endian uint16.
    func testParsesWideBpm() {
        // 300 bpm as 0x012C, little-endian.
        let (bpm, _) = HeartRateMeasurement.parse([0x01, 0x2C, 0x01])!
        XCTAssertEqual(bpm, 300)
    }

    /// Bit 2 (energy) then bit 3 (R-R): energy is skipped, R-R ticks convert
    /// to milliseconds (1024 ticks = 1000 ms).
    func testParsesEnergyAndRRIntervals() {
        // flags 0x0C: energy expended + R-R intervals.
        // bpm 71, energy 0x002A, two R-R values: 1024 ticks (1000 ms) and 512 ticks (500 ms).
        let payload: [UInt8] = [0x0C, 71,
                                0x2A, 0x00,
                                0x00, 0x04, 0x00, 0x02]
        let (bpm, rr) = HeartRateMeasurement.parse(payload)!
        XCTAssertEqual(bpm, 71)
        XCTAssertEqual(rr, [1000, 500])
    }

    /// Truncated payloads (flags only, or flags + half a wide bpm) parse to
    /// nil instead of trapping.
    func testTruncatedPayloadsAreNil() {
        XCTAssertNil(HeartRateMeasurement.parse([]))
        XCTAssertNil(HeartRateMeasurement.parse([0x00]))
        XCTAssertNil(HeartRateMeasurement.parse([0x01, 0x80]))
    }
}