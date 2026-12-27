import CoreBluetooth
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

    func testHeartRateIsWantedByDefaultAndCanBeSwitchedWithoutALink() {
        let strap = Strap()
        XCTAssertTrue(strap.wantsHeartRate)
        strap.wantsHeartRate = false
        XCTAssertFalse(strap.wantsHeartRate, "remembered for the next link")
        strap.connect(to: "00000000-0000-0000-0000-000000000001")
        strap.disconnect()
        XCTAssertFalse(strap.wantsHeartRate, "a disconnect does not forget it")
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

    // MARK: The manual-disconnect flag and stale delayed reconnects

    /// A deliberate disconnect stops the auto-reconnect, and a fresh connect
    /// re-arms it: without the clear, the flag disconnect() sets would keep
    /// auto-reconnect off for good after any manual disconnect.
    func testConnectClearsTheManualDisconnectFlag() {
        let strap = Strap()
        strap.connect(to: "00000000-0000-0000-0000-000000000001")
        strap.disconnect()
        XCTAssertTrue(strap.manuallyDisconnected,
                      "a deliberate disconnect stops the auto-reconnect")
        strap.connect(to: "00000000-0000-0000-0000-000000000001")
        XCTAssertFalse(strap.manuallyDisconnected,
                       "a fresh connect must clear the flag, or auto-reconnect stays off for ever")
        strap.disconnect()
    }

    /// disconnect() invalidates any delayed reconnect already in flight (the
    /// generation bump) and releases the scheduled-reconnect latch: a stuck
    /// reconnectScheduled would block the next drop's reconnect.
    func testDisconnectInvalidatesDelayedReconnectsAndReleasesTheLatch() {
        let strap = Strap()
        let generation = strap.connectionGeneration
        strap.reconnectScheduled = true
        strap.disconnect()
        XCTAssertGreaterThan(strap.connectionGeneration, generation,
                             "the generation invalidates delayed reconnects scheduled before the disconnect")
        XCTAssertFalse(strap.reconnectScheduled,
                       "a stuck reconnectScheduled would block the next drop's reconnect")
    }

    /// disconnect() clears the per-link state that must not survive into the
    /// next session: the link lifetime, the reassembly buffers (half a frame)
    /// and the restored-link mark.
    func testDisconnectClearsThePerLinkState() {
        let strap = Strap()
        strap.linkUpAt = Date()
        strap.restoredLink = true
        strap.fragmentBuffers[CBUUID(string: "180D")] = FrameAccumulator()
        strap.disconnect()
        XCTAssertNil(strap.linkUpAt, "the link lifetime is gone with the link")
        XCTAssertFalse(strap.restoredLink)
        XCTAssertTrue(strap.fragmentBuffers.isEmpty,
                      "half a frame must not survive into the next session")
    }

    /// An open history session hears about a deliberate disconnect the same
    /// way it hears about a drop: the un-acked records stay on the strap.
    func testDisconnectTellsTheOpenHistorySession() {
        let strap = Strap()
        let session = strap.syncHistory()
        var dropped = false
        session.onEvent = { if case .linkDropped = $0 { dropped = true } }
        strap.disconnect()
        XCTAssertTrue(dropped, "an open drain hears the link went away")
        XCTAssertTrue(session.finished)
    }

    /// The per-link receive state the drop path clears: half a frame and
    /// pending console writes must not leak into the next session. The drop
    /// callback itself needs a live CBPeripheral, so the clear it calls is
    /// what gets tested here.
    func testClearLinkReceiveStateEmptiesTheBuffers() {
        let strap = Strap()
        strap.fragmentBuffers[CBUUID(string: "FD4B0005-CCE1-4033-93CE-002D5875F58A")] = FrameAccumulator()
        strap.pendingConsoleWrites = [Data([0x01])]
        strap.helloSent = true
        strap.clockedThisLink = true
        strap.clearLinkReceiveState()
        XCTAssertTrue(strap.fragmentBuffers.isEmpty)
        XCTAssertTrue(strap.pendingConsoleWrites.isEmpty)
        XCTAssertFalse(strap.helloSent)
        XCTAssertFalse(strap.clockedThisLink)
    }
}
