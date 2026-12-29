import CoreBluetooth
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

    /// The field case (a reported overnight drop): a settled link drops, the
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

    // MARK: ReconnectPolicy.stallCheck (the stuck-connect watchdog)

    /// The stall cut: an attempt pending at or past the timeout is stuck.
    /// The field case (21 Dec 2026): one attempt sat 2 h 20 min pending in a
    /// broken handshake before CoreBluetooth errored it.
    func testStalledConnectAtOrPastTheTimeout() {
        XCTAssertEqual(ReconnectPolicy.stallCheck(pendingFor: 600, timeout: 600), .stalled,
                       "exactly the timeout counts as stuck")
        XCTAssertEqual(ReconnectPolicy.stallCheck(pendingFor: 8400, timeout: 600), .stalled)
    }

    /// Under the timeout the attempt goes on, and the watchdog looks again
    /// when the rest has passed. It used to end there.
    func testPendingConnectUnderTheTimeoutAsksForTheRest() {
        XCTAssertEqual(ReconnectPolicy.stallCheck(pendingFor: 5, timeout: 600), .again(after: 595))
    }

    /// A host that disables the watchdog (`0`) never stalls: the overnight
    /// pending connect is then held forever, as before the watchdog.
    func testZeroTimeoutDisablesTheStallCut() {
        XCTAssertEqual(ReconnectPolicy.stallCheck(pendingFor: 100_000, timeout: 0), .never)
    }

    // MARK: PowerPlan

    func testBluetoothOnConnectsOnlyWhatIsWantedAndNotUnderWay() {
        XCTAssertEqual(PowerPlan.action(state: .poweredOn, linkUp: false, wantsLink: true, connectPending: false), .connect)
        XCTAssertEqual(PowerPlan.action(state: .poweredOn, linkUp: false, wantsLink: false, connectPending: false), .nothing)
        XCTAssertEqual(PowerPlan.action(state: .poweredOn, linkUp: true, wantsLink: true, connectPending: false), .nothing)
        XCTAssertEqual(PowerPlan.action(state: .poweredOn, linkUp: false, wantsLink: true, connectPending: true), .nothing)
    }

    func testBluetoothGoneDropsALinkAndHoldsAnAttempt() {
        for state in [CBManagerState.poweredOff, .resetting, .unauthorized, .unsupported] {
            XCTAssertEqual(PowerPlan.action(state: state, linkUp: true, wantsLink: true, connectPending: false), .dropLink)
            XCTAssertEqual(PowerPlan.action(state: state, linkUp: false, wantsLink: true, connectPending: true), .holdAttempt)
            XCTAssertEqual(PowerPlan.action(state: state, linkUp: false, wantsLink: false, connectPending: false), .nothing)
        }
        XCTAssertEqual(PowerPlan.action(state: .unknown, linkUp: true, wantsLink: true, connectPending: false), .nothing,
                       "unknown is only the moment before the first report")
    }

    // MARK: ReconnectPolicy.isOurWatchdogCancel

    /// Only a cancel still in flight, with no link up, is ours. A link that
    /// came up means the attempt answered before the cancel landed: the
    /// callback is a real drop and must go through the normal path.
    func testWatchdogCancelRecognisedOnlyWhileInFlightAndLinkDown() {
        XCTAssertTrue(ReconnectPolicy.isOurWatchdogCancel(cancelInFlight: true, linkUp: false))
        XCTAssertFalse(ReconnectPolicy.isOurWatchdogCancel(cancelInFlight: true, linkUp: true))
        XCTAssertFalse(ReconnectPolicy.isOurWatchdogCancel(cancelInFlight: false, linkUp: false))
        XCTAssertFalse(ReconnectPolicy.isOurWatchdogCancel(cancelInFlight: false, linkUp: true))
    }

    // MARK: ReconnectPolicy.delayedReconnectMayAct

    /// A delayed reconnect is only valid within its own generation: a
    /// disconnect() bumps the generation, and a closure scheduled before
    /// that must not act on the fresh connection connect(to:) then builds.
    func testDelayedReconnectMayActOnlyWithinItsGeneration() {
        XCTAssertTrue(ReconnectPolicy.delayedReconnectMayAct(scheduledGeneration: 4, currentGeneration: 4))
        XCTAssertFalse(ReconnectPolicy.delayedReconnectMayAct(scheduledGeneration: 3, currentGeneration: 4),
                       "a reconnect scheduled before the disconnect is stale")
        XCTAssertFalse(ReconnectPolicy.delayedReconnectMayAct(scheduledGeneration: 5, currentGeneration: 4))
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

    // MARK: HeartRatePlan

    func testHeartRateFollowsTheWishOnALiveLink() {
        XCTAssertEqual(HeartRatePlan.action(wanted: true, linkUp: true, hasCharacteristic: true), .subscribe)
        XCTAssertEqual(HeartRatePlan.action(wanted: false, linkUp: true, hasCharacteristic: true), .unsubscribe)
    }

    func testHeartRateIsLeftAloneWithoutALinkOrCharacteristic() {
        for wanted in [true, false] {
            XCTAssertEqual(HeartRatePlan.action(wanted: wanted, linkUp: false, hasCharacteristic: true), .leave)
            XCTAssertEqual(HeartRatePlan.action(wanted: wanted, linkUp: true, hasCharacteristic: false), .leave)
        }
    }
}
