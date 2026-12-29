import XCTest
@testable import Gosling

/// The heart-rate signals of the historical record: the BPM byte, its
/// duplicate, and the RR interval block.
final class HistoricalHeartRateTests: XCTestCase {
    private func record(_ payload: [UInt8]) throws -> HistoricalRecord {
        let frame = makeTestFrame(payload: payload)
        guard case .historical(let record)? = frame.dataPacket else {
            throw WrongShape(expected: "historical record")
        }
        return record
    }

    func testHeartRateByteDecodes() throws {
        let record = try record(HistoricalTestBytes.payload())
        XCTAssertEqual(record.heartRate, 58)
        XCTAssertEqual(record.heartRateAlt, 58, "@37 duplicates @22")
    }

    func testZeroHeartRateByteIsNil() throws {
        let record = try record(HistoricalTestBytes.payload(heartRate: 0, heartRateAlt: 0, rrCount: 0))
        XCTAssertNil(record.heartRate, "0 = no beat detected that second")
    }

    func testRRIntervalsMatchTheCountByte() throws {
        let two = try record(HistoricalTestBytes.payload(rrCount: 2))
        XCTAssertEqual(two.rrIntervalCount, 2)
        XCTAssertEqual(two.rrIntervals, [1027, 1008])

        let one = try record(HistoricalTestBytes.payload(rrCount: 1))
        XCTAssertEqual(one.rrIntervalCount, 1)
        XCTAssertEqual(one.rrIntervals, [1027])

        let none = try record(HistoricalTestBytes.payload(rrCount: 0))
        XCTAssertEqual(none.rrIntervalCount, 0)
        XCTAssertEqual(none.rrIntervals, [])
    }

    func testFourRRSlotsAreReadWhenCountCoversThem() throws {
        // Count 3 and 4 read their slots (the writer packs up to four);
        // the builder fills 950/930 for slots 3/4.
        let three = try record(HistoricalTestBytes.payload(rrCount: 3))
        XCTAssertEqual(three.rrIntervals.count, 3)
        let four = try record(HistoricalTestBytes.payload(rrCount: 4))
        XCTAssertEqual(four.rrIntervals.count, 4)
    }

    func testHeartRateFromIntervalsIs60000OverRR1() throws {
        let record = try record(HistoricalTestBytes.payload(rr1: 1027))
        XCTAssertEqual(try XCTUnwrap(record.heartRateFromIntervals), 60000.0 / 1027.0,
                       accuracy: 0.001)
    }

    func testZeroFirstIntervalGivesNoHeartRate() throws {
        let record = try record(HistoricalTestBytes.payload(rrCount: 1, rr1: 0))
        XCTAssertEqual(record.rrIntervals, [0])
        XCTAssertNil(record.heartRateFromIntervals, "60000 / 0 is not a heart rate")
    }

    /// The golden two-RR night record, byte for byte from the Dec 14
    /// capture: HR 58, RR 1027/1008 ms. Skipped when the private
    /// capture is not present (the public tree ships synthetic twins).
    func testGoldenFixtureNightRecord() throws {
        guard let fixture = try Fixture.bundledOrPrivate("overnight-historical-record") else {
            throw XCTSkip("private capture not present")
        }
        let frames = fixture.events.compactMap(\.parsedFrame)
        guard case .historical(let record)? = frames.first?.dataPacket else {
            return XCTFail("first fixture event is not a historical record")
        }
        XCTAssertEqual(record.recordIndex, 0x011A_0474)
        XCTAssertEqual(record.unixTime, 1_797_262_157)
        XCTAssertEqual(record.heartRate, 58)
        XCTAssertEqual(record.heartRateAlt, 58)
        XCTAssertEqual(record.rrIntervalCount, 2)
        XCTAssertEqual(record.rrIntervals, [1027, 1008])
        XCTAssertEqual(record.date, Date(timeIntervalSince1970: 1_797_262_157))
    }

    /// The golden no-beat record: HR byte 0, RR count 0.
    func testGoldenFixtureNoBeatRecord() throws {
        guard let fixture = try Fixture.bundledOrPrivate("overnight-historical-record") else {
            throw XCTSkip("private capture not present")
        }
        let frames = fixture.events.compactMap(\.parsedFrame)
        guard case .historical(let record)? = frames.last?.dataPacket else {
            return XCTFail("last fixture event is not a historical record")
        }
        XCTAssertNil(record.heartRate)
        XCTAssertEqual(record.rrIntervalCount, 0)
        XCTAssertEqual(record.rrIntervals, [])
        XCTAssertNil(record.heartRateFromIntervals)
    }
}