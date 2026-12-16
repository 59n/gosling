import XCTest
@testable import Gosling

/// ``BatteryLevel``: the pure decode of the standard Battery Level
/// characteristic (0x2A19). One byte, 0 to 100 percent.
final class BatteryLevelTests: XCTestCase {

    func testEmptyPayloadIsNil() {
        XCTAssertNil(BatteryLevel.percent(from: []))
    }

    func testZeroPercent() {
        XCTAssertEqual(BatteryLevel.percent(from: [0]), 0)
    }

    func testMidRange() {
        XCTAssertEqual(BatteryLevel.percent(from: [57]), 57)
    }

    func testHundredPercent() {
        XCTAssertEqual(BatteryLevel.percent(from: [100]), 100)
    }

    func testAboveHundredIsNil() {
        XCTAssertNil(BatteryLevel.percent(from: [101]))
    }

    func testExtraBytesAreIgnored() {
        // The standard value is one byte; trailing bytes do not change it.
        XCTAssertEqual(BatteryLevel.percent(from: [57, 9]), 57)
    }
}
