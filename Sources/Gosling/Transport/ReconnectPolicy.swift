import Foundation

/// What to do after the link drops: issue the connect at once, or wait out
/// the cooldown first.
///
/// A pending `central.connect` has no timeout: iOS holds it and wakes a
/// suspended app the moment the strap is back, which is exactly what an
/// overnight background link needs. A `DispatchQueue` wait, by contrast,
/// never fires while the app is suspended, so a drop that always waited the
/// cooldown left nothing to reconnect until the app was opened. The measured
/// cooldown (``LinkEtiquette/reconnectCooldown``) still guards the case it
/// was measured for: a link that drops soon after it came up, the fast-cycle
/// pattern that gets a dead link accepting writes and answering nothing.
/// That case happens with the app awake, where the timer does fire. So a
/// link that was up at least the cooldown reconnects immediately, and a
/// short-lived link (or one that never came up) waits the cooldown.
enum ReconnectPolicy {
    /// The drop response: connect right now, or connect after a wait.
    enum Step: Equatable {
        /// Issue the connect at once; it stays pending until the strap answers.
        case connectNow
        /// Wait the given number of seconds before connecting.
        case connectAfter(TimeInterval)
    }

    /// Decides the drop response from how long the dropped link was up.
    /// - Parameter linkLifetime: seconds the dropped link was up, nil when it
    ///   never came up.
    /// - Returns: `.connectNow` when the link was up at least the cooldown;
    ///   otherwise `.connectAfter(cooldown)`.
    static func step(linkLifetime: TimeInterval?, cooldown: TimeInterval = LinkEtiquette.reconnectCooldown) -> Step {
        guard let lifetime = linkLifetime, lifetime >= cooldown else { return .connectAfter(cooldown) }
        return .connectNow
    }

    /// Whether a FAILED connect attempt schedules a retry instead of ending
    /// in the terminal ``ConnectionPhase/failed(_:)``.
    ///
    /// A failed attempt (an encryption failure, a timeout while pairing, the
    /// strap answering nothing) is a drop like any other: the link never came
    /// up, so the retry waits the measured cooldown (``step(linkLifetime:)``
    /// with no lifetime). Ending instead killed the whole retry chain on the
    /// first failed shot, and the strap stayed dead until the app built a
    /// fresh session. The conditions mirror ``scheduleReconnect``'s own
    /// guards: auto-reconnect on, not a deliberate disconnect, no reconnect
    /// already in flight, and a peripheral to retry with.
    /// - Returns: true when the attempt should be retried after the cooldown.
    static func retriesFailedConnect(autoReconnect: Bool,
                                     manuallyDisconnected: Bool,
                                     reconnectScheduled: Bool,
                                     hasTarget: Bool) -> Bool {
        autoReconnect && !manuallyDisconnected && !reconnectScheduled && hasTarget
    }

    /// Whether a pending connect attempt has sat long enough to count as
    /// stuck: ``elapsed`` seconds pending against a
    /// ``LinkEtiquette/connectStallTimeout`` that is not disabled.
    ///
    /// The stall watchdog arms itself with the timeout and re-checks here
    /// when it fires, so a host that lowered the timeout mid-attempt still
    /// gets the shorter cut. Pure, so the cut is testable without a strap.
    static func connectStalled(pendingFor elapsed: TimeInterval, timeout: TimeInterval) -> Bool {
        timeout > 0 && elapsed >= timeout
    }

    /// Whether a `didFailToConnect` / `didDisconnectPeripheral` callback is the answer to the
    /// watchdog's own cancel of a stuck attempt, rather than a genuine failure or drop.
    ///
    /// True only while the cancel is in flight AND no link came up. A link that came up
    /// (`linkUpAt != nil`) means the attempt answered before the cancel landed, so the callback
    /// is a real drop and must go through the normal path. Pure, so the callback handling is
    /// testable without CoreBluetooth; the caller consumes the flag (one use) and re-issues
    /// the connect instead of calling `onDisconnect`.
    static func isOurWatchdogCancel(cancelInFlight: Bool, linkUp: Bool) -> Bool {
        cancelInFlight && !linkUp
    }

    /// Whether a delayed reconnect closure scheduled at generation
    /// `scheduledGeneration` may still act when the strap is now at
    /// `currentGeneration`.
    ///
    /// `disconnect()` bumps the generation: a reconnect scheduled before a
    /// deliberate disconnect must not fire into the fresh connection
    /// ``Strap/connect(to:)`` then builds (it would reconnect the old target
    /// onto the new manager). Pure, so the staleness cut is testable
    /// without a strap; the delayed closure in `Strap.scheduleReconnect`
    /// is the caller.
    static func delayedReconnectMayAct(scheduledGeneration: Int, currentGeneration: Int) -> Bool {
        scheduledGeneration == currentGeneration
    }
}

/// What to do with the live heart-rate subscription, for ``Strap/wantsHeartRate``.
enum HeartRatePlan: Equatable {
    case leave, subscribe, unsubscribe

    /// Without a link or without the characteristic there is nothing to write:
    /// the next discovery pass asks again.
    static func action(wanted: Bool, linkUp: Bool, hasCharacteristic: Bool) -> HeartRatePlan {
        guard linkUp, hasCharacteristic else { return .leave }
        return wanted ? .subscribe : .unsubscribe
    }
}

/// The notify writes for one characteristic on a subscription pass.
enum NotifyPlan {
    /// The writes to send: `[true]` normally; `[false, true]` when a restored
    /// link reports it already notifying (that subscription can be stale: the
    /// characteristic claims `isNotifying == true` yet delivers nothing, and
    /// `setNotifyValue(true)` on it is a no-op). One off-then-on cycle
    /// re-arms it; NOOP hit this in the field (their issue #613) and fixed
    /// restored links the same way.
    static func notifyWrites(isNotifying: Bool, restoredLink: Bool) -> [Bool] {
        restoredLink && isNotifying ? [false, true] : [true]
    }
}
