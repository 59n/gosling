import XCTest
@testable import Gosling

/// ``StrapModel``: the serial prefix is how the strap attests what it is,
/// so the mapping is small and every branch is worth a test.
final class StrapModelTests: XCTestCase {

    func testFiveAmSerialIsMg() {
        XCTAssertEqual(StrapModel.from(serial: "5AM12345678"), .mg)
    }

    func testFiveAgSerialIsFiveZeroEvenLowercaseAndPadded() {
        // Whitespace and case must not decide the model.
        XCTAssertEqual(StrapModel.from(serial: "  5ag  "), .fiveZero)
        XCTAssertEqual(StrapModel.from(serial: "5AG87654321"), .fiveZero)
    }

    func testUnknownSerialsStayUnknown() {
        // Unknown is NOT an MG: anything unrecognised stays off the
        // MG-only surface until the strap attests to it.
        XCTAssertEqual(StrapModel.from(serial: "MGB12345678"), .unknown)
        XCTAssertEqual(StrapModel.from(serial: ""), .unknown)
        XCTAssertEqual(StrapModel.from(serial: "    "), .unknown)
    }

    func testHelloReportsItsModel() throws {
        // The bundled hello fixture's serial is "0000000000": no known
        // prefix, so the hello reports unknown.
        let fixture = try Fixture.bundled("hello-session-20261213")
        let frame = try XCTUnwrap(Frame(fixture.events[2].rawBytes))
        let response = try XCTUnwrap(frame.response)
        let hello = try XCTUnwrap(Hello(response: response))
        XCTAssertEqual(hello.serial, "0000000000")
        XCTAssertEqual(hello.model, .unknown)
    }

    func testModelNumberWinsOverSerialAndHardware() {
        // The model number is the strap's own statement from the Device
        // Information service and decides first. Observed in the field:
        // one MG reports model "MG" with serial "MGB…" and hardware
        // revision "WS50_r03".
        XCTAssertEqual(
            StrapModel.from(modelNumber: "MG", serial: "MGB12345678", hardwareRevision: "WS50_r03"),
            .mg)
        XCTAssertEqual(
            StrapModel.from(modelNumber: "5.0", serial: "5AG87654321", hardwareRevision: "WG50_r52"),
            .fiveZero)
        // Whitespace and case must not decide, like the serial rule.
        XCTAssertEqual(StrapModel.from(modelNumber: " mg ", serial: nil, hardwareRevision: nil), .mg)
    }

    func testWg50HardwareSaysFiveZero() {
        // No model number (a strap that does not answer DIS): "WG50"
        // hardware is 5.0. Observed "WG50_r52" on a plain 5.0.
        XCTAssertEqual(
            StrapModel.from(modelNumber: nil, serial: "5AG87654321", hardwareRevision: "WG50_r52"),
            .fiveZero)
    }

    func testWg50HardwareWithAnAmSerialIsAContradiction() {
        // 5.0 hardware on a strap whose serial says 5AM: the two fields
        // disagree, so neither is trusted.
        XCTAssertEqual(
            StrapModel.from(modelNumber: nil, serial: "5AM12345678", hardwareRevision: "WG50_r52"),
            .unknown)
    }

    func testModelNumberFallsBackToTheSerialPrefix() {
        // Nothing in the model number or hardware: the serial rule that
        // already existed still decides.
        XCTAssertEqual(StrapModel.from(modelNumber: nil, serial: "5AM12345678", hardwareRevision: nil), .mg)
        XCTAssertEqual(StrapModel.from(modelNumber: nil, serial: "5AG87654321", hardwareRevision: nil), .fiveZero)
        XCTAssertEqual(
            StrapModel.from(modelNumber: "9.9", serial: "5AG87654321", hardwareRevision: nil),
            .fiveZero)
    }

    func testNothingIsUnknown() {
        XCTAssertEqual(StrapModel.from(modelNumber: nil, serial: nil, hardwareRevision: nil), .unknown)
        XCTAssertEqual(StrapModel.from(modelNumber: "  ", serial: "   ", hardwareRevision: nil), .unknown)
    }
}