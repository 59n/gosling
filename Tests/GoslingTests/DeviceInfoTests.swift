import XCTest
@testable import Gosling

/// ``DeviceInfo``: the accumulated DIS reading. The struct is data; the
/// thing worth testing is ``DeviceInfo/model``, which resolves the five
/// fields through ``StrapModel/from(modelNumber:serial:hardwareRevision:)``.
final class DeviceInfoTests: XCTestCase {

    func testEmptyReadingIsUnknown() {
        // A fresh DeviceInfo (every field nil) attests to nothing: not an
        // MG, so MG-only features stay off.
        XCTAssertEqual(DeviceInfo().model, .unknown)
    }

    func testModelNumberAloneDecides() {
        var mg = DeviceInfo()
        mg.modelNumber = "MG"
        XCTAssertEqual(mg.model, .mg)
        var fiveZero = DeviceInfo()
        fiveZero.modelNumber = "5.0"
        XCTAssertEqual(fiveZero.model, .fiveZero)
    }

    func testFieldsFillInUntilTheModelIsKnown() {
        var info = DeviceInfo()
        XCTAssertEqual(info.model, .unknown)   // nothing has landed yet
        info.serialNumber = "5AG87654321"      // a serial landed first
        XCTAssertEqual(info.model, .fiveZero)
        info.modelNumber = "MG"                // ...then the strap corrected itself
        XCTAssertEqual(info.model, .mg)
    }

    func testEquatableCarriesEveryField() {
        var a = DeviceInfo()
        a.manufacturerName = "WHOOP Inc."
        var b = DeviceInfo()
        XCTAssertNotEqual(a, b)
        b.manufacturerName = "WHOOP Inc."
        XCTAssertEqual(a, b)
    }
}