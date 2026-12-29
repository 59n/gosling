import XCTest
@testable import Gosling

/// The temperature signals of the historical record: the two auxiliary
/// temperatures and the skin temperature.
final class HistoricalTemperatureTests: XCTestCase {
    private func record(_ payload: [UInt8]) throws -> HistoricalRecord {
        let frame = makeTestFrame(payload: payload)
        guard case .historical(let record)? = frame.dataPacket else {
            throw WrongShape(expected: "historical record")
        }
        return record
    }

    func testAuxTemperaturesAreSignedI16DividedBy10() throws {
        let record = try record(HistoricalTestBytes.payload(tempAux1: 332, tempAux2: 332))
        XCTAssertEqual(record.temperatureAuxiliary1, 33.2, accuracy: 0.001)
        XCTAssertEqual(record.temperatureAuxiliary2, 33.2, accuracy: 0.001)
    }

    func testAuxTemperaturesHandleNegativeValues() throws {
        // The writer stores (int)(float * 10), signed: a cold strap
        // reads below zero. -3.5 C must not decode as +6553.3.
        let record = try record(HistoricalTestBytes.payload(tempAux1: -35, tempAux2: -1))
        XCTAssertEqual(record.temperatureAuxiliary1, -3.5, accuracy: 0.001)
        XCTAssertEqual(record.temperatureAuxiliary2, -0.1, accuracy: 0.001)
    }

    func testSkinTemperatureIsU16DividedBy100() throws {
        let record = try record(HistoricalTestBytes.payload(skinTemp: 3305))
        XCTAssertEqual(record.skinTemperature, 33.05, accuracy: 0.001)
    }

    func testSkinTemperatureSpansAmbientToWornRange() throws {
        // The capture spans 22.4...36.3 C: ambient air and worn skin.
        let ambient = try record(HistoricalTestBytes.payload(skinTemp: 2240))
        XCTAssertEqual(ambient.skinTemperature, 22.4, accuracy: 0.001)
        let worn = try record(HistoricalTestBytes.payload(skinTemp: 3630))
        XCTAssertEqual(worn.skinTemperature, 36.3, accuracy: 0.001)
    }

    /// The golden night record's temperatures: aux 33.2/33.2 C, skin
    /// 33.05 C (worn), and the golden no-beat record's cooler 30.76 C.
    func testGoldenFixtureTemperatures() throws {
        guard let fixture = try Fixture.bundledOrPrivate("overnight-historical-record") else {
            throw XCTSkip("private capture not present")
        }
        let frames = fixture.events.compactMap(\.parsedFrame)
        guard case .historical(let night)? = frames.first?.dataPacket else {
            return XCTFail("first fixture event is not a historical record")
        }
        XCTAssertEqual(night.temperatureAuxiliary1, 33.2, accuracy: 0.01)
        XCTAssertEqual(night.temperatureAuxiliary2, 33.2, accuracy: 0.01)
        XCTAssertEqual(night.skinTemperature, 33.05, accuracy: 0.01)

        guard case .historical(let noBeat)? = frames.last?.dataPacket else {
            return XCTFail("last fixture event is not a historical record")
        }
        XCTAssertEqual(noBeat.temperatureAuxiliary1, 30.5, accuracy: 0.01)
        XCTAssertEqual(noBeat.temperatureAuxiliary2, 29.9, accuracy: 0.01)
        XCTAssertEqual(noBeat.skinTemperature, 30.76, accuracy: 0.01)
    }
}