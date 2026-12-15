import XCTest
@testable import Gosling

/// The connection lifecycle and bond state as public API: the phase starts
/// at .disconnected, every real transition reports through onPhase exactly
/// once, and repeated identical sets are no-ops (the delegate plumbing fires
/// the same transition from several CoreBluetooth callbacks).
@MainActor
final class StrapLifecycleTests: XCTestCase {
    func testStartsDisconnectedAndUnknownBond() {
        let strap = Strap()
        XCTAssertEqual(strap.phase, .disconnected)
        XCTAssertEqual(strap.bondState, .unknown,
                       "the strap works unbonded, but the app cannot know that before the first connect")
    }

    func testSetPhaseReportsOnceAndIgnoresRepeats() {
        let strap = Strap()
        var seen: [Strap.ConnectionPhase] = []
        strap.onPhase = { seen.append($0) }

        strap.setPhase(.connecting)
        strap.setPhase(.connecting)          // duplicate: no second report
        strap.setPhase(.connected)
        strap.setPhase(.reconnecting(after: 30))
        strap.setPhase(.failed("gone"))
        strap.setPhase(.disconnected)

        XCTAssertEqual(seen, [.connecting, .connected,
                              .reconnecting(after: 30), .failed("gone"), .disconnected])
        XCTAssertEqual(strap.phase, .disconnected)
    }

    func testSetBondReportsOnceAndIgnoresRepeats() {
        let strap = Strap()
        var seen: [Strap.BondState] = []
        strap.onBondChange = { seen.append($0) }

        strap.setBond(.unbonded)
        strap.setBond(.unbonded)             // duplicate: no second report
        strap.setBond(.bonded)
        strap.setBond(.unbonded)

        XCTAssertEqual(seen, [.unbonded, .bonded, .unbonded])
        XCTAssertEqual(strap.bondState, .unbonded,
                       "the measured default: the strap runs unbonded in every capture")
    }

    func testConnectMovesPhaseToConnecting() {
        let strap = Strap()
        var seen: [Strap.ConnectionPhase] = []
        strap.onPhase = { seen.append($0) }
        strap.connect(to: "00000000-0000-0000-0000-000000000001")
        XCTAssertEqual(strap.phase, .connecting,
                       "the phase flips at the call, not at CoreBluetooth's first callback")
        XCTAssertEqual(seen, [.connecting])
    }

    func testDisconnectReturnsToDisconnected() {
        let strap = Strap()
        strap.setPhase(.connected)
        strap.disconnect()
        XCTAssertEqual(strap.phase, .disconnected)
    }

    func testAutoClockRunsOncePerLink() {
        let strap = Strap()
        XCTAssertTrue(strap.claimAutoClock(), "the first hello on a link clocks the strap")
        XCTAssertFalse(strap.claimAutoClock(), "a second hello on the same link does not clock it again")
        strap.disconnect()
        XCTAssertTrue(strap.claimAutoClock(), "a new link clocks again")
    }

    func testAutoClockOffNeverClaims() {
        let strap = Strap()
        strap.autoClockOnHello = false
        XCTAssertFalse(strap.claimAutoClock())
        XCTAssertFalse(strap.clockedThisLink, "turning it off leaves the link unmarked")
    }
}