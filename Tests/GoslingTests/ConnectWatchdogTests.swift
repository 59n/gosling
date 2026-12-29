import XCTest
@testable import Gosling

/// The stuck-connect watchdog wiring (``Strap/markConnectIssued`` and the
/// timer it arms): an attempt pending past ``Strap/connectStallTimeout`` is
/// cancelled and handed to the reconnect loop, a cleared watchdog stays
/// silent, and a disabled timeout (`0`) never fires. The pure cut itself is
/// ``ReconnectPolicy.stallCheck``, tested in ReconnectPolicyTests.
@MainActor
final class ConnectWatchdogTests: XCTestCase {

    /// Marking an attempt issued stamps the issue time, so the cut has a
    /// start to measure from; clearing ends it.
    func testMarkStampsTheIssueTimeAndClearEndsIt() {
        let strap = Strap()
        strap.markConnectIssued()
        XCTAssertNotNil(strap.connectIssuedAt)
        strap.clearConnectWatchdog()
        XCTAssertNil(strap.connectIssuedAt)
        XCTAssertFalse(strap.watchdogCancelInFlight)
    }

    /// A short timeout stands in for the field stall: the timer fires, the
    /// log says the attempt was cancelled, and the handover goes through the
    /// reconnect loop. Headless (no manager, no peripheral) the loop's own
    /// no-peripheral guard lands the phase in .failed, the same guard a real
    /// drop with nothing to retry hits.
    func testStalledAttemptIsCancelledAndHandedToTheRetryLoop() async {
        let strap = Strap()
        var logs: [String] = []
        strap.onLog = { logs.append($0) }
        strap.connectStallTimeout = 0.1
        strap.markConnectIssued()

        // Serve the main queue long enough for the watchdog timer to fire.
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { cont.resume() }
        }

        XCTAssertTrue(logs.contains { $0.contains("cancelling the attempt") },
                      "the stall must say so in the log, got: \(logs)")
        XCTAssertNil(strap.connectIssuedAt, "the fired watchdog retires the attempt")
        XCTAssertEqual(strap.phase, .failed("link dropped with no peripheral to reconnect"),
                       "headless: the handover hits scheduleReconnect's no-peripheral guard")
    }

    /// The answered-or-ended paths keep the watchdog quiet: with no attempt
    /// issued, a fired (or never-armed) timer changes nothing.
    func testNoAttemptIssuedMeansNoStall() async {
        let strap = Strap()
        var logs: [String] = []
        strap.onLog = { logs.append($0) }
        strap.connectStallTimeout = 0.1
        // Nothing issued: no timer, and a phase move to .connecting alone
        // must not cancel anything.
        strap.setPhase(.connecting)

        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { cont.resume() }
        }

        XCTAssertTrue(logs.isEmpty, "no attempt, no stall line: \(logs)")
        XCTAssertEqual(strap.phase, .connecting)
    }

    /// `markConnectIssued` clears the cancel flag, so a re-issue that goes
    /// through it must set the flag only after the call returns (the
    /// re-issue path does); a flag set before it would be wiped.
    func testMarkConnectIssuedClearsTheCancelFlag() {
        let strap = Strap()
        strap.watchdogCancelInFlight = true
        strap.markConnectIssued()
        XCTAssertFalse(strap.watchdogCancelInFlight)
    }

    /// The timer can fire before the timeout has passed. The watchdog then has
    /// to wait for the rest: it used to end there, with the attempt pending.
    func testAnEarlyTimerIsArmedAgain() {
        let strap = Strap()
        strap.markConnectIssued()
        strap.connectWatchdogFired()
        XCTAssertNotNil(strap.connectIssuedAt, "the attempt is still pending")
        XCTAssertNotNil(strap.connectWatchdog, "and still watched")
        strap.clearConnectWatchdog()
    }

    /// Lowering the timeout counts for the attempt that is already pending.
    func testAChangedTimeoutTakesEffectMidAttempt() async throws {
        let strap = Strap()
        strap.markConnectIssued()
        strap.connectStallTimeout = 0.1
        try await Task.sleep(for: .seconds(0.5))
        XCTAssertNil(strap.connectIssuedAt, "the old timer would have waited ten minutes")
    }

    /// `0` disables the watchdog: an attempt issued with it on stays pending
    /// forever, the overnight behaviour from before the watchdog existed.
    func testZeroTimeoutNeverFires() async {
        let strap = Strap()
        strap.connectStallTimeout = 0
        strap.markConnectIssued()
        XCTAssertNotNil(strap.connectIssuedAt)

        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { cont.resume() }
        }

        XCTAssertNotNil(strap.connectIssuedAt, "a disabled watchdog leaves the attempt pending")
        XCTAssertEqual(strap.phase, .disconnected, "nothing was cancelled or rescheduled")
    }
}