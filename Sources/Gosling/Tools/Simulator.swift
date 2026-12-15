/// Replays a recorded fixture as if the strap were live.
///
/// The simulator is the "own no strap" story: build your app against a
/// fixture and get the same frames a real strap sent, including the link
/// behavior we captured (hello handshake, lock state, link drops and
/// reconnects).
///
/// # Deterministic mode
///
/// Replay runs with no CoreBluetooth anywhere: the events stream out in
/// recorded order, optionally paced. Your app's logic sees the same
/// sequence a live strap would produce, which makes it testable in CI,
/// on a simulator, and on a desk with the strap in a drawer.
///
/// # Timing
///
/// Frame sessions were logged without per-frame timestamps, so the
/// faithful pacing is not recoverable from the captures; the
/// ``Simulator/ReplayOptions/intervalMs`` option gives every event the
/// same delay instead (0 = as fast as the consumer can take them, the CI
/// default). Console sessions carry
/// their timestamps inside the text.
///
/// # Link drops
///
/// The measured link etiquette is baked in: when a replayed event's note
/// says the strap disconnected (the reboot case in
/// `link-drop-reconnect`), replay pauses for
/// ``ReplayOptions/dropPauseMs`` (default: the real strap's 30-second
/// reconnect cooldown) before the strap "comes back". Shorter pauses buy
/// a link that accepts writes and answers nothing, which is exactly what
/// the test strap taught us.
public struct Simulator: Sendable {
    /// The capture being replayed.
    public let fixture: Fixture

    /// Creates a simulator over a fixture.
    public init(fixture: Fixture) {
        self.fixture = fixture
    }

    /// The recorded events, in order, exactly as the strap sent them.
    public var events: [FixtureEvent] {
        fixture.events
    }

    /// How a replay paces itself.
    public struct ReplayOptions: Sendable {
        /// A delay after every event, in milliseconds. Zero (the default)
        /// replays as fast as the consumer can take events.
        public var intervalMs: UInt32 = 0

        /// Whether a "the strap disconnected" note pauses the replay for
        /// ``dropPauseMs`` before the next event. True by default: the
        /// capture's own link behavior, kept.
        public var pauseOnDisconnect = true

        /// How long a disconnect pause lasts, in milliseconds. Default
        /// 30,000: the measured reconnect cooldown of the test strap
        /// (2-10s cooldowns fail every cycle, 30-60s all pass).
        public var dropPauseMs: UInt32 = 30_000

        /// Creates options.
        public init(intervalMs: UInt32 = 0,
                    pauseOnDisconnect: Bool = true,
                    dropPauseMs: UInt32 = 30_000) {
            self.intervalMs = intervalMs
            self.pauseOnDisconnect = pauseOnDisconnect
            self.dropPauseMs = dropPauseMs
        }
    }

    /// Replays the capture as a live strap would: every event, in recorded
    /// order, optionally paced, pausing where the real strap dropped.
    ///
    /// The stream finishes when the capture runs out. Nothing in here
    /// touches CoreBluetooth: this is the deterministic mode.
    ///
    /// ```swift
    /// let simulator = Simulator(fixture: try Fixture.bundled("hello-session-20261213"))
    /// for await event in simulator.replay() {
    ///     // the strap, one recorded frame at a time
    /// }
    /// ```
    public func replay(options: ReplayOptions = ReplayOptions()) -> AsyncStream<FixtureEvent> {
        let events = fixture.events
        return AsyncStream { continuation in
            let task = Task {
                for event in events {
                    if Task.isCancelled { break }
                    continuation.yield(event)
                    var delayMs = options.intervalMs
                    if options.pauseOnDisconnect,
                       event.note?.lowercased().contains("disconnect") == true {
                        delayMs += options.dropPauseMs
                    }
                    if delayMs > 0 {
                        try? await Task.sleep(nanoseconds: UInt64(delayMs) * 1_000_000)
                    }
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}