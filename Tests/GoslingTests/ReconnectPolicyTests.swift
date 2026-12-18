import XCTest
@testable import Gosling

/// The pure post-drop decisions: when the reconnect goes out at once and
/// when the measured cooldown is waited (``ReconnectPolicy``), and which
/// notify writes a subscription pass sends (``NotifyPlan``).
final class ReconnectPolicyTests: XCTestCase {

    // MARK: ReconnectPolicy

    /// A link that never came up has no measured lifetime to lean on: wait
    /// the cooldown, the pattern the measurement covers.
    func testNilLifetimeWaitsTheCooldown() {
        XCTAssertEqual(ReconnectPolicy.step(linkLifetime: nil),
                       .connectAfter(LinkEtiquette.reconnectCooldown))
    }

    /// The fast-cycle case: a link that dropped well before the cooldown was
    /// up still waits it out (2-10s cooldowns measured dead every cycle).
    func testShortLifetimeWaitsTheCooldown() {
        XCTAssertEqual(ReconnectPolicy.step(linkLifetime: 5),
                       .connectAfter(LinkEtiquette.reconnectCooldown))
        XCTAssertEqual(ReconnectPolicy.step(linkLifetime: 29.9),
                       .connectAfter(LinkEtiquette.reconnectCooldown),
                       "just under the cooldown still waits")
    }

    /// A settled link reconnects at once: the pending connect has no timeout
    /// and wakes a suspended app when the strap is back.
    func testLifetimeAtOrPastTheCooldownConnectsNow() {
        XCTAssertEqual(ReconnectPolicy.step(linkLifetime: 30), .connectNow,
                       "exactly the cooldown counts as settled")
        XCTAssertEqual(ReconnectPolicy.step(linkLifetime: 3600), .connectNow)
    }

    /// The cooldown parameter is honoured when a caller passes its own.
    func testCustomCooldown() {
        XCTAssertEqual(ReconnectPolicy.step(linkLifetime: 10, cooldown: 20),
                       .connectAfter(20))
        XCTAssertEqual(ReconnectPolicy.step(linkLifetime: 20, cooldown: 20),
                       .connectNow)
    }

    // MARK: ReconnectPolicy.failedConnect retry decision

    /// The field case (Kern report K-FA1E): a settled link drops, the
    /// pending connect FAILS ("Failed to encrypt the connection"). The
    /// attempt must be retried, not terminal — otherwise the retry chain
    /// dies on the first failed shot and the strap stays dead until a
    /// fresh session.
    func testFailedConnectRetriesWhenIdle() {
        XCTAssertTrue(ReconnectPolicy.retriesFailedConnect(
            autoReconnect: true,
            manuallyDisconnected: false,
            reconnectScheduled: false,
            hasTarget: true))
    }

    /// Auto-reconnect off: the failure is terminal, as before.
    func testFailedConnectWithAutoReconnectOffIsTerminal() {
        XCTAssertFalse(ReconnectPolicy.retriesFailedConnect(
            autoReconnect: false,
            manuallyDisconnected: false,
            reconnectScheduled: false,
            hasTarget: true))
    }

    /// A deliberate disconnect wins over the retry: the caller asked to be
    /// done, the failure must not resurrect the link.
    func testFailedConnectAfterManualDisconnectIsTerminal() {
        XCTAssertFalse(ReconnectPolicy.retriesFailedConnect(
            autoReconnect: true,
            manuallyDisconnected: true,
            reconnectScheduled: false,
            hasTarget: true))
    }

    /// A reconnect already in flight: the failure must not stack a second
    /// timer on top of it.
    func testFailedConnectWithReconnectScheduledIsTerminal() {
        XCTAssertFalse(ReconnectPolicy.retriesFailedConnect(
            autoReconnect: true,
            manuallyDisconnected: false,
            reconnectScheduled: true,
            hasTarget: true))
    }

    /// No peripheral to retry with (the wanted one was never adopted):
    /// terminal, the same shape as the drop path's no-peripheral guard.
    func testFailedConnectWithNoTargetIsTerminal() {
        XCTAssertFalse(ReconnectPolicy.retriesFailedConnect(
            autoReconnect: true,
            manuallyDisconnected: false,
            reconnectScheduled: false,
            hasTarget: false))
    }

    /// The retry for a failed attempt waits the measured cooldown: no link
    /// ever came up, so there is no lifetime to lean on. The fast-cycle
    /// pattern the cooldown was measured for is exactly what a chain of
    /// failed connects can become.
    func testFailedConnectRetryWaitsTheCooldown() {
        XCTAssertEqual(ReconnectPolicy.step(linkLifetime: nil),
                       .connectAfter(LinkEtiquette.reconnectCooldown))
    }

    // MARK: NotifyPlan

    /// A fresh link subscribes with a single write, whether or not the
    /// characteristic claims notifying.
    func testFreshLinkSubscribesWithOneWrite() {
        XCTAssertEqual(NotifyPlan.notifyWrites(isNotifying: false, restoredLink: false), [true])
        XCTAssertEqual(NotifyPlan.notifyWrites(isNotifying: true, restoredLink: false), [true])
    }

    /// A restored link whose characteristic already reports notifying gets
    /// the off-then-on cycle: that subscription can be stale, and a plain
    /// re-subscribe on it is a no-op.
    func testRestoredNotifyingCharacteristicGetsTheOffOnCycle() {
        XCTAssertEqual(NotifyPlan.notifyWrites(isNotifying: false, restoredLink: true), [true],
                       "not yet notifying: the plain write arms it")
        XCTAssertEqual(NotifyPlan.notifyWrites(isNotifying: true, restoredLink: true), [false, true])
    }
}