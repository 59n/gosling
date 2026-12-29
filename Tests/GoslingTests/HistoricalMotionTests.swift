import XCTest
@testable import Gosling

/// The motion signals of the historical record: the gravity vector, the
/// motion-intensity float, and the activity classifier byte.
final class HistoricalMotionTests: XCTestCase {
    private func record(_ payload: [UInt8]) throws -> HistoricalRecord {
        let frame = makeTestFrame(payload: payload)
        guard case .historical(let record)? = frame.dataPacket else {
            throw WrongShape(expected: "historical record")
        }
        return record
    }

    func testGravityIsLittleEndianFloatsAt45_49_53() throws {
        let record = try record(HistoricalTestBytes.payload(
            gravity: (-0.058, 1.001, 0.106)))
        XCTAssertEqual(record.gravity.x, -0.058, accuracy: 0.0001)
        XCTAssertEqual(record.gravity.y, 1.001, accuracy: 0.0001)
        XCTAssertEqual(record.gravity.z, 0.106, accuracy: 0.0001)
    }

    func testMotionIntensityIsLEFloatAt41() throws {
        let record = try record(HistoricalTestBytes.payload(motionIntensity: 4.2612))
        XCTAssertEqual(record.motionIntensity, 4.2612, accuracy: 0.0001)
    }

    func testBytes10And32AreExposedRaw() throws {
        var payload = HistoricalTestBytes.payload()
        payload[10 - 8] = 130
        payload[32 - 8] = 128
        let record = try record(payload)
        XCTAssertEqual(record.unknownByte10, 130)
        XCTAssertEqual(record.unknownByte32, 128)
    }

    /// Every named byte reads from its own offset: the payload holds a
    /// different value in each neighbour.
    func testStrideLightSettingAndMarkerOffsets() throws {
        var payload = HistoricalTestBytes.payload(stepCounter: 0x1111)
        for (offset, value) in [(35, 0x35), (36, 0x90), (59, 109), (60, 0), (61, 0x61),
                                (75, 0x00), (76, 0x07), (77, 0x77), (78, 0x78), (79, 178), (80, 0x80)] {
            payload[offset - 8] = UInt8(value)
        }
        let record = try record(payload)
        XCTAssertEqual(record.strideCentiseconds, 109)
        XCTAssertEqual(record.lightSetting, 1792)
        XCTAssertEqual(record.spo2BurstMarker, 178)
        XCTAssertEqual(record.unknownByte36, 0x90)
        // The raw tail keeps its shape: @75 and @79 are still in it.
        XCTAssertEqual(Array(record.undecodedTail[15..<20]), [0x00, 0x07, 0x77, 0x78, 178])
    }

    @available(*, deprecated)
    func testOldNamesStillReadTheSameBytes() throws {
        var payload = HistoricalTestBytes.payload()
        payload[36 - 8] = 0x90
        payload[59 - 8] = 109
        let record = try record(payload)
        XCTAssertEqual(record.unknownWord59, 109)
        XCTAssertEqual(record.hrQualityFlags, 0x90)
    }

    func testActivityClassifiesStillWalkingRunning() throws {
        XCTAssertEqual(try record(HistoricalTestBytes.payload(activity: 0)).activity, .still)
        XCTAssertEqual(try record(HistoricalTestBytes.payload(activity: 1)).activity, .walking)
        XCTAssertEqual(try record(HistoricalTestBytes.payload(activity: 2)).activity, .running)
    }

    func testActivityOutsideClassifierRangeIsNil() throws {
        XCTAssertNil(try record(HistoricalTestBytes.payload(activity: 3)).activity,
                     "the writer clamps to 0...2; 3 would be wire noise")
    }

    /// The golden walk record from the Dec 14 capture: the capture's
    /// highest-motion walk record.
    func testGoldenFixtureWalkRecord() throws {
        guard let fixture = try Fixture.bundledOrPrivate("overnight-historical-record") else {
            throw XCTSkip("private capture not present")
        }
        let frames = fixture.events.compactMap(\.parsedFrame)
        guard case .historical(let record)? = frames[1].dataPacket else {
            return XCTFail("middle fixture event is not a historical record")
        }
        XCTAssertEqual(record.activity, .walking)
        XCTAssertEqual(record.heartRate, 76)
        XCTAssertEqual(record.motionIntensity, 4.2612, accuracy: 0.001)
        // Gravity swung off the z axis: the strap moved.
        XCTAssertEqual(record.gravity.x, 0.353, accuracy: 0.01)
        XCTAssertLessThan(abs(record.gravity.z), 0.9, "z axis tilted away from straight-down")
    }
}