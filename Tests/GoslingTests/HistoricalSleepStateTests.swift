import XCTest
@testable import Gosling

/// The wear and sleep state byte of the historical record (frame offset
/// 81), packed as:
/// bits 4-5 sleep stage, bits 2-3 sustained walk, bits 0-1 movement.
final class HistoricalSleepStateTests: XCTestCase {
    private func record(_ sleepByte: UInt8) throws -> HistoricalRecord.SleepState {
        let frame = makeTestFrame(payload: HistoricalTestBytes.payload(sleepByte: sleepByte))
        guard case .historical(let record)? = frame.dataPacket else {
            throw WrongShape(expected: "historical record")
        }
        return record.sleepState
    }

    func testPackingUnpacksAllThreeFields() throws {
        // 0x2D = 0010 1101: stage 2 (asleep), sustained walk 3, movement 1.
        let state = try record(0x2D)
        XCTAssertEqual(state.stage, .asleep)
        XCTAssertEqual(state.sustainedWalk, 3)
        XCTAssertEqual(state.movement, 1)
    }

    func testStageNames() throws {
        XCTAssertEqual(try record(0x00).stage, .awake)
        XCTAssertEqual(try record(0x10).stage, .still)
        XCTAssertEqual(try record(0x20).stage, .asleep)
        XCTAssertEqual(try record(0x30).stage, .up)
    }

    func testMovementAndSustainedWalkNeverBleedIntoEachOther() throws {
        // Max values in every field at once: nothing shifts.
        let state = try record(0xFF)
        XCTAssertEqual(state.stage, .up)
        XCTAssertEqual(state.sustainedWalk, 3)
        XCTAssertEqual(state.movement, 3)
    }

    /// The pre-#7 names still read the same bits.
    @available(*, deprecated)
    func testDeprecatedNamesStillReadTheSameBits() throws {
        let state = try record(0x2D)
        XCTAssertEqual(state.onWrist, state.movement)
        XCTAssertEqual(state.wakeQuality, state.sustainedWalk)
    }

    /// The golden night record: sleep byte 0x01 = awake, movement 1.
    func testGoldenFixtureSleepByte() throws {
        guard let fixture = try Fixture.bundledOrPrivate("overnight-historical-record") else {
            throw XCTSkip("private capture not present")
        }
        let frames = fixture.events.compactMap(\.parsedFrame)
        guard case .historical(let night)? = frames.first?.dataPacket else {
            return XCTFail("first fixture event is not a historical record")
        }
        XCTAssertEqual(night.sleepState.stage, .awake)
        XCTAssertEqual(night.sleepState.movement, 1)

        guard case .historical(let noBeat)? = frames.last?.dataPacket else {
            return XCTFail("last fixture event is not a historical record")
        }
        XCTAssertEqual(noBeat.sleepState.movement, 0, "the no-beat record has the movement bit clear")
    }
}