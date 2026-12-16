import XCTest
@testable import Gosling

/// The ECG plans: pure write lists, so the order and payloads an app is
/// told to send are testable without a connected strap.
final class EcgPlanTests: XCTestCase {

    func testStartPlanOrderAndPayloads() {
        let plan = Strap.ecgStartPlan(wrist: .right)
        XCTAssertEqual(plan.count, 5)
        XCTAssertEqual(plan.map(\.command), [123, 139, 125, 20, 124])
        XCTAssertEqual(plan.map(\.params), [
            [0x01, 0x01],                 // wrist selection: right = 1
            [0x01, 0x01],                 // filtered gate on
            [0x01, 0x01],                 // raw save on
            [0x00],                       // abort historical transmits
            [0x01, 0x02],                 // ECG generation START
        ])
    }

    func testStartPlanCarriesTheChosenWrist() {
        XCTAssertEqual(Strap.ecgStartPlan(wrist: .left).first?.params, [0x01, 0x02])
        XCTAssertEqual(Strap.ecgStartPlan(wrist: .right).first?.params, [0x01, 0x01])
    }

    func testRestartPlan() {
        let plan = Strap.ecgRestartPlan()
        XCTAssertEqual(plan.map(\.command), [20, 124])
        XCTAssertEqual(plan.map(\.params), [[0x00], [0x01, 0x03]])
    }

    func testStopPlan() {
        let plan = Strap.ecgStopPlan()
        XCTAssertEqual(plan.map(\.command), [124, 125, 139])
        XCTAssertEqual(plan.map(\.params), [
            [0x01, 0x01],                 // ECG generation STOP
            [0x01, 0x00],                 // raw save off
            [0x01, 0x00],                 // filtered gate off
        ])
    }

    func testRawValues() {
        XCTAssertEqual(Strap.EcgWrist.right.rawValue, 1)
        XCTAssertEqual(Strap.EcgWrist.left.rawValue, 2)
        XCTAssertEqual(Strap.EcgControl.stop.rawValue, 1)
        XCTAssertEqual(Strap.EcgControl.start.rawValue, 2)
        XCTAssertEqual(Strap.EcgControl.restart.rawValue, 3)
    }
}