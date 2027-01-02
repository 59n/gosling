@preconcurrency import CoreBluetooth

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
/// So a link that was up at least the cooldown reconnects immediately, and a
/// short-lived link (or one that never came up) waits the cooldown.
///
/// That short case also happens in the background: iOS wakes the app for a
/// link that comes up and drops again within seconds, and suspends it before
/// the wait is over. `BackgroundHold` asks for the time, and when iOS does not
/// give all of it the connect goes out early. A link that may be a dead one is
/// better than a night with nothing pending.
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

    /// How long a ``Strap/renewLink()`` waits for the old link to be gone.
    static let renewalLimit: TimeInterval = 10
    /// How often it looks.
    static let renewalPoll: TimeInterval = 0.5

    /// Whether a link may be renewed now. A link younger than the cooldown is
    /// left alone, because replacing links that fast is what the cooldown was
    /// measured for. So is one that carries a download or an ECG reading.
    static func mayRenew(linkLifetime: TimeInterval?, historyRunning: Bool, ecgRunning: Bool) -> Bool {
        step(linkLifetime: linkLifetime) == .connectNow && !historyRunning && !ecgRunning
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

    /// What the stuck-connect watchdog does when it looks at a pending attempt.
    enum StallCheck: Equatable {
        /// The watchdog is off (a timeout of 0).
        case never
        /// Not stuck yet: look again after this many seconds.
        case again(after: TimeInterval)
        /// Pending for the whole timeout: cancel and issue it anew.
        case stalled
    }

    /// The verdict on an attempt that has been pending for `elapsed` seconds.
    ///
    /// A timer that fires early (or a timeout that changed meanwhile) asks for
    /// the remainder, so the watchdog never ends while an attempt is pending.
    static func stallCheck(pendingFor elapsed: TimeInterval, timeout: TimeInterval) -> StallCheck {
        guard timeout > 0 else { return .never }
        return elapsed >= timeout ? .stalled : .again(after: timeout - elapsed)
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
    /// `disconnect()`, `connect(to:)` and every new or cancelled cooldown bump
    /// the generation: a reconnect scheduled before a
    /// deliberate disconnect must not fire into the fresh connection
    /// ``Strap/connect(to:)`` then builds (it would reconnect the old target
    /// onto the new manager). Pure, so the staleness cut is testable
    /// without a strap; `Strap.endCooldown` is the caller.
    static func delayedReconnectMayAct(scheduledGeneration: Int, currentGeneration: Int) -> Bool {
        scheduledGeneration == currentGeneration
    }
}

/// What a change of the Bluetooth state means for the connection.
///
/// iOS does not promise a disconnect callback for a link that Bluetooth going
/// off took away, and a pending connect is gone for good, so both are decided
/// from the state itself.
enum PowerPlan {
    enum Action: Equatable {
        case nothing
        /// Bluetooth is on and the app wants a link: connect.
        case connect
        /// The link went with Bluetooth: treat it as a drop.
        case dropLink
        /// Nothing was up, but an attempt or a cooldown was running: forget
        /// it, and connect when Bluetooth is back.
        case holdAttempt
    }

    static func action(state: CBManagerState, linkUp: Bool, wantsLink: Bool, connectPending: Bool) -> Action {
        if state == .poweredOn {
            return wantsLink && !linkUp && !connectPending ? .connect : .nothing
        }
        guard isDown(state) else { return .nothing }
        if linkUp { return .dropLink }
        return wantsLink ? .holdAttempt : .nothing
    }

    /// Whether Bluetooth is known to be unusable. `.unknown` is only the
    /// moment before the first report.
    static func isDown(_ state: CBManagerState) -> Bool {
        state != .poweredOn && state != .unknown
    }

    /// The phase to show while the app wants a link and Bluetooth is down.
    static func waitingPhase(_ state: CBManagerState) -> Strap.ConnectionPhase {
        switch state {
        case .unauthorized: return .failed("Bluetooth is not allowed for this app")
        case .unsupported: return .failed("this device has no usable Bluetooth")
        default: return .connecting
        }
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
