import Foundation

/// The measured manners of the strap's BLE link.
///
/// These are not guesses. Every constant here was measured on the test
/// strap (fw 50.44.1.0) across dozens of sessions and
/// recorded with its measurement. Other clients get them wrong or rediscover
/// them the hard way; the harness bakes them in.
public enum LinkEtiquette {
    /// Seconds to wait after a dropped link before reconnecting.
    ///
    /// Measured: 2-10s cooldowns fail every cycle, 30-60s all pass. The strap
    /// needs roughly 30 seconds to clean up after a dropped connection.
    /// Reconnecting sooner gets you a dead link that accepts writes and
    /// answers nothing.
    ///
    /// The wait now applies only to a link that dropped soon after it came up
    /// (or never came up): that is the fast-cycle pattern this measurement
    /// covers. A link that was up at least this long reconnects immediately
    /// with a pending connect, which survives app suspension (see
    /// `ReconnectPolicy`). The wait is also cut short when iOS is about to
    /// suspend the app: a wait does not survive suspension, a pending connect
    /// does.
    public static let reconnectCooldown: TimeInterval = 30

    /// How long a connect attempt may sit pending before Gosling cancels it
    /// and re-issues a fresh pending connect at once.
    ///
    /// A pending connect has no timeout on iOS, and that is a feature: it
    /// survives app suspension and completes the moment the strap is back,
    /// which is what an overnight background link needs. But an attempt can
    /// also sit in a broken handshake and never answer: measured on a field
    /// phone (21 Dec 2026), one attempt stayed pending 2 h 20 min before
    /// CoreBluetooth errored it, and the strap banked five hours of records
    /// in the meantime. Ten minutes is far longer than any healthy connect
    /// (seconds) and cancels only an attempt that has answered nothing at
    /// all; the re-issue keeps a pending connect in place (a cooldown wait
    /// would leave nothing to wake a suspended app), so the overnight
    /// feature survives. The cooldown still paces real drops and genuine
    /// failed connects. ``Strap/connectStallTimeout`` overrides it; `0`
    /// disables the watchdog.
    public static let connectStallTimeout: TimeInterval = 600

    /// How many console commands to pack into one BLE write.
    ///
    /// Measured: the strap answers every line of a batch of 8 commands.
    /// Fewer writes, and one long-lived connection survives 15+ writes
    /// without the strap dropping it.
    public static let maxBatchPerWrite = 8

    /// The MTU the strap negotiates on connect.
    ///
    /// Observed on every session: the connect banner prints "mtu = 247".
    /// Frames larger than this get split, so the harness never assumes more.
    public static let negotiatedMTU = 247

    /// The strap's three answer states, measured live.
    ///
    /// - `awake`: worn and sensing. Answers everything.
    /// - `halfAsleep`: off-wrist but recent. Takes writes, answers nothing.
    ///   A test run (30 writes over 2 minutes) landed every write
    ///   and got zero replies in this state.
    /// - `deepSleep`: long off-wrist. Writes do not even land. Only a wrist
    ///   shake or a `blueutil` power cycle revives it.
    public enum StrapState: String, Sendable {
        /// Worn and sensing: answers everything.
        case awake
        /// Off the wrist for a short while: takes writes, answers nothing.
        case halfAsleep
        /// Off the wrist for a long while: writes do not land. A wrist
        /// shake brings it back.
        case deepSleep
    }
}