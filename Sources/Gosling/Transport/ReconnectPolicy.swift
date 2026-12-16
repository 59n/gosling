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
