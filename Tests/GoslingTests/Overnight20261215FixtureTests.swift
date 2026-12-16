import XCTest
@testable import Gosling

/// The Dec 15 overnight fixture: six real 0x12 records from the first
/// full-night test-strap wear, chosen because each one carries testimony
/// the wearer wrote down (lights-out at 05:28) or the decode attested
/// (SpO2 bursts of exactly 30 records). The strap never needs to exist
/// for these assertions to mean something.
final class Overnight20261215FixtureTests: XCTestCase {

    private func records() throws -> [HistoricalRecord] {
        guard let fixture = try Fixture.bundledOrPrivate("overnight-20261215-sleep-spo2") else {
            throw XCTSkip("private capture not present")
        }
        return fixture.events.compactMap { event in
            guard let frame = event.parsedFrame,
                  case .historical(let record) = frame.dataPacket else { return nil }
            return record
        }
    }

    /// All six events decode as historical records, in fixture order.
    func testEveryEventDecodesAsHistoricalRecord() throws {
        guard let fixture = try Fixture.bundledOrPrivate("overnight-20261215-sleep-spo2") else {
            throw XCTSkip("private capture not present")
        }
        let decoded = try records()
        XCTAssertEqual(decoded.count, fixture.events.count)
        XCTAssertEqual(decoded.count, 6)
    }

    /// The four sleep stages, each against the wearer's written-down
    /// schedule: awake + still in bed before the 05:28 lights-out,
    /// asleep after it, and the 14-minute up blip at 09:31...09:45.
    func testSleepStagesMatchWrittenDownSchedule() throws {
        let recs = try records()
        XCTAssertEqual(recs[0].sleepState.stage, .awake)      // 04:25 in bed
        XCTAssertEqual(recs[1].sleepState.stage, .still)      // 04:36 in bed, still
        XCTAssertEqual(recs[2].sleepState.stage, .asleep)     // 05:57, after lights-out
        XCTAssertEqual(recs[3].sleepState.stage, .asleep)     // 05:57:45
        XCTAssertEqual(recs[4].sleepState.stage, .asleep)     // 06:25, mid-night
        XCTAssertEqual(recs[5].sleepState.stage, .up)         // 09:33, the blip
    }

    /// Every record on this wear carries on-wrist 0 (bits 0-1): the
    /// strap was worn, but the byte says the detector was not reporting
    /// on-wrist these seconds. The captures only ever carry 0 and 1,
    /// and this fixture pins the 0 side of real worn records.
    func testOnWristBitsAreZero() throws {
        for record in try records() {
            XCTAssertEqual(record.sleepState.onWrist, 0)
        }
    }

    /// The SpO2 burst's head and tail: the head carries a status code
    /// (20, outside 70...100), the tail a percentage (100). Both are
    /// the strap's own bytes at @82; only the percentage decodes.
    func testSpO2BurstHeadConvergesAndTailSettles() throws {
        let recs = try records()
        XCTAssertNil(recs[2].sleepSpO2, "burst head: 20 is a status code, not a percentage")
        XCTAssertEqual(recs[2].spo2Candidate, 20)
        XCTAssertEqual(recs[3].sleepSpO2, 100, "burst tail must carry the settled reading")
        XCTAssertNil(recs[0].sleepSpO2, "awake record: the estimator is idle, @82 must be 0")
        XCTAssertNil(recs[4].sleepSpO2)
        XCTAssertNil(recs[5].sleepSpO2)
    }

    /// The timestamps are the testimony: each record's unix second lands
    /// where the fixture note says it happened, and recordIndex advances
    /// with time (the strap's monotonic lifetime counter).
    func testTimestampsAndRecordIndices() throws {
        let recs = try records()
        let times = recs.map(\.unixTime)
        XCTAssertEqual(times, [1_797_305_100, 1_797_305_772, 1_797_310_635,
                               1_797_310_665, 1_797_312_300, 1_797_323_580])
        XCTAssertEqual(times, times.sorted(), "records must be in time order")
        for a in recs.indices.dropLast() {
            XCTAssertLessThan(recs[a].recordIndex, recs[a + 1].recordIndex,
                              "recordIndex must advance with time")
        }
    }

    /// The awake records carry heartbeats (HR 59) and near-zero motion:
    /// a still person in bed. The fixture is also a check that motion
    /// stays below 0.05 on every one of these still records.
    func testStillNightRecords() throws {
        let recs = try records()
        for record in recs {
            XCTAssertLessThan(record.motionIntensity, 0.05,
                              "a still night record should read < 0.05 motion")
            XCTAssertNotNil(record.heartRate, "every one of these seconds has a beat")
        }
        XCTAssertEqual(recs[0].heartRate, 59)
    }
}