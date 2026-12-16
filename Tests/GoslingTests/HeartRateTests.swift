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

    /// Bit 3 (energy) then bit 4 (R-R): energy is skipped, and the R-R
    /// words are milliseconds already on 5.0/MG straps (not the spec's
    /// 1/1024-second ticks), so the expected values are the raw words.
    func testParsesEnergyAndRRIntervals() {
        // flags 0x18: energy expended + R-R intervals.
        // bpm 71, energy 0x002A, two R-R words: 1024 ms and 512 ms.
        let payload: [UInt8] = [0x18, 71,
                                0x2A, 0x00,
                                0x00, 0x04, 0x00, 0x02]
        let (bpm, rr) = HeartRateMeasurement.parse(payload)!
        XCTAssertEqual(bpm, 71)
        XCTAssertEqual(rr, [1024, 512])
    }

    /// Flags 0x16 (contact supported + detected + R-R): the contact bits
    /// change no layout, and the two R-R words are milliseconds.
    func testParsesContactFlagsWithRR() {
        // 1000 ms as 0x03E8 and 857 ms as 0x0359, little-endian.
        let payload: [UInt8] = [0x16, 60, 0xE8, 0x03, 0x59, 0x03]
        let (bpm, rr) = HeartRateMeasurement.parse(payload)!
        XCTAssertEqual(bpm, 60)
        XCTAssertEqual(rr, [1000, 857])
    }

    /// Flags 0x06 (contact supported + detected, no R-R): no intervals.
    func testParsesContactFlagsWithoutRR() {
        let (bpm, rr) = HeartRateMeasurement.parse([0x06, 62])!
        XCTAssertEqual(bpm, 62)
        XCTAssertEqual(rr, [])
    }

    /// Bit 0 set together with R-R present: a 16-bit bpm, then the words.
    func testParsesWideBpmWithRR() {
        // flags 0x11: uint16 bpm + R-R. 300 bpm as 0x012C, one word of 900 ms.
        let payload: [UInt8] = [0x11, 0x2C, 0x01, 0x84, 0x03]
        let (bpm, rr) = HeartRateMeasurement.parse(payload)!
        XCTAssertEqual(bpm, 300)
        XCTAssertEqual(rr, [900])
    }

    /// Truncated payloads (flags only, or flags + half a wide bpm) parse to
    /// nil instead of trapping.
    func testTruncatedPayloadsAreNil() {
        XCTAssertNil(HeartRateMeasurement.parse([]))
        XCTAssertNil(HeartRateMeasurement.parse([0x00]))
        XCTAssertNil(HeartRateMeasurement.parse([0x01, 0x80]))
    }
}