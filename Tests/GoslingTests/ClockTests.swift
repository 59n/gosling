import XCTest
@testable import Gosling

/// SET_CLOCK: unix seconds as a little-endian u32, then four zeros.
final class ClockTests: XCTestCase {
    func testSecondsGoOutLittleEndian() {
        // 0x6B200000 is 1,797,259,264 s: 14 Dec 2026 14:41:04 UTC.
        XCTAssertEqual(Strap.clockParams(Date(timeIntervalSince1970: 1_797_259_264)),
                       [0x00, 0x00, 0x20, 0x6B, 0, 0, 0, 0])
    }

    /// These used to crash the app: a `Date` holds more than the wire can.
    func testDatesOutsideTheRangeAreClamped() {
        let first: [UInt8] = [0, 0, 0, 0, 0, 0, 0, 0]
        let last: [UInt8] = [0xFF, 0xFF, 0xFF, 0xFF, 0, 0, 0, 0]
        XCTAssertEqual(Strap.clockParams(.distantFuture), last)
        XCTAssertEqual(Strap.clockParams(Date(timeIntervalSince1970: .infinity)), last)
        XCTAssertEqual(Strap.clockParams(.distantPast), first)
        XCTAssertEqual(Strap.clockParams(Date(timeIntervalSince1970: -.infinity)), first)
        XCTAssertEqual(Strap.clockParams(Date(timeIntervalSince1970: .nan)), first)
    }

    @MainActor func testSetClockTakesAnyDate() {
        let strap = Strap()
        strap.setClock(to: .distantFuture)
        strap.setClock(to: Date(timeIntervalSince1970: .nan))
    }
}
