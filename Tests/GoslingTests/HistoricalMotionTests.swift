import XCTest
@testable import Gosling

/// The motion signals of the historical record: the gravity vector, the
/// motion-intensity float, and the activity classifier byte.
final class HistoricalMotionTests: XCTestCase {
    private func record(_ payload: [UInt8]) throws -> HistoricalRecord {
        let frame = makeTestFrame(payload: payload)
        guard case .historical(let record)? = frame.dataPacket else {
            throw XCTSkip("not a historical record")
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