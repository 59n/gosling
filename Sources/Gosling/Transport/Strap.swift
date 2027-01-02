@preconcurrency import CoreBluetooth
import Foundation

/// A live connection to one strap: the CoreBluetooth transport plus the
/// hello handshake.
///
/// # Lifecycle
///
/// 1. ``connect(to:)`` connects and discovers the service.
/// 2. The moment the write characteristic is ready, the fixed client hello
///    (cmd 0x91) goes out automatically.
/// 3. The strap answers twice: first PENDING (an empty body), then SUCCESS
///    with the full 128-byte identity. ``onHello`` fires with the parsed
///    ``Hello``. No answer within 10 seconds, and the hello goes out again;
///    after three such waits ``onLinkProblem`` says the strap is silent.
/// 4. Every other frame the strap sends arrives on ``onFrame``.
///
/// # Threading
///
/// The central manager is created on the main queue (CoreBluetooth's default
/// when the queue argument is nil), so the whole class is main-actor
/// isolated: callbacks arrive on main, state is main-state, no locking.
///
/// # Files
///
/// This file holds the connection type and its state. Next to it:
/// `StrapBrowser.swift` (scanning), `Strap+Commands.swift` (the command
/// senders: arm, clock, history), `Strap+Ecg.swift` (the ECG commands),
/// `Strap+Link.swift` (what happens when a link comes up, fails or drops),
/// `StrapRadio.swift` (the calls into CoreBluetooth) and
/// `Strap+CoreBluetooth.swift` (the callbacks out of it). The decisions are
/// small pure types: `ReconnectPolicy`, `PowerPlan`, `HelloHandshake` and
/// `CommandWriteQueue`.
@MainActor public final class Strap: NSObject {
    /// Creates a strap connection.
    ///
    /// - Parameter restoreIdentifier: opt-in iOS state restoration. Give
    ///   the connection a stable identifier and iOS rebuilds the strap
    ///   link (and this `Strap`'s delegate attachment) when the system
    ///   relaunches a backgrounded app, so an overnight link survives the
    ///   app being dropped. See <doc:BackgroundUse>. Default nil: today's
    ///   behaviour, the link dies with the app.
    public init(restoreIdentifier: String? = nil) {
        self.restoreIdentifier = restoreIdentifier
        super.init()
    }

    /// The CoreBluetooth state-restoration identifier this connection was
    /// created with, nil by default. Read it to render or log what
    /// restoration key the app owns; the init is the only way to set it.
    public let restoreIdentifier: String?

    /// The 16-byte hello frame every session opens with, byte for
    /// byte: SOF, revision, length 8,
    /// routing app->strap, header CRC, then payload 23 00 91 03 (command,
    /// seq 0, hello, param 3 = "give me the revision-3 hello with lock
    /// info").
    ///
    /// Firmware 50.41.1.0 refuses revision 3. Gosling then asks for revision 1
    /// by itself, and ``Hello/lock`` is nil.
    public static let clientHello: [UInt8] = [
        0xAA, 0x01, 0x08, 0x00, 0x00, 0x01, 0xE6, 0x71,
        0x23, 0x00, 0x91, 0x03, 0x2D, 0x35, 0x90, 0x62,
    ]

    /// The same frame asking for revision 1, for a strap that refuses
    /// revision 3 (issue #9: answered by a 5.0 on 50.41.1.0).
    static let clientHelloRevision1: [UInt8] = [
        0xAA, 0x01, 0x08, 0x00, 0x00, 0x01, 0xE6, 0x71,
        0x23, 0x00, 0x91, 0x01, 0x01, 0x54, 0x9E, 0x8C,
    ]

    /// Called when the hello reply parses. The strap's whole identity in one
    /// shot: serial, firmware, battery, lock state.
    ///
    /// With ``autoClockOnHello`` on, the commands that set the clock are
    /// already on their way, ahead of anything you send from here, so
    /// ``syncHistory()`` is safe to call right in this callback. Only when a
    /// sync is running already, started before the hello was answered, do they
    /// wait until it ends: setting the clock in the middle would stop its data.
    public var onHello: ((Hello) -> Void)?

    /// Called for every intact frame the strap sends of a type Gosling knows,
    /// except the hello reply that ``onHello`` reports.
    public var onFrame: ((Frame) -> Void)?

    /// Called when a link drops or a connect attempt fails, also when Gosling
    /// then reconnects by itself (``autoReconnect`` decides that). Bluetooth
    /// going away under a live link counts as a drop. It can come twice then:
    /// for the drop, and for the reconnect that fails because Bluetooth is off.
    ///
    /// Not called for your own ``disconnect()``, nor when ``connect(to:)``
    /// leaves one strap for another. Not called either when you already took
    /// over from ``HistorySync/Event/linkDropped``, which comes just before it.
    ///
    /// You may call ``disconnect()`` and ``connect(to:)`` in here: Gosling
    /// then leaves the reconnecting to you.
    public var onDisconnect: ((Error?) -> Void)?

    /// Called when the strap REFUSES an acknowledged write. The strap sometimes
    /// rejects the write-response type on a perfectly healthy link (measured:
    /// the dogfood phone's hello write), and `send(command:params:seq:)`
    /// retries the refused bytes fire-and-forget, before any later command. This fires so a dogfood app
    /// can see the refusals instead of guessing at silence.
    public var onWriteRefusal: ((Error?) -> Void)?

    /// Called for every live heart-rate sample on the STANDARD heart-rate
    /// profile (0x2A37): the bpm, plus any R-R intervals in milliseconds
    /// (empty when the sample carried none).
    ///
    /// This source needs nothing armed: the strap sends it over the standard
    /// Bluetooth Heart Rate service, unbonded and at ~1 Hz. The other live
    /// source is ``RealtimeSample``, after ``armRealtimeHR()``.
    ///
    /// The strap has a setting for this, "broadcast heart rate", and remembers
    /// it. While it is off no value comes, although the subscription is
    /// accepted; ``armRealtimeHR()`` still delivers. Measured on an MG with
    /// firmware 50.41.1.0 (2027-01-02): off, nothing for a minute on the wrist;
    /// switched on, the first value within half a second. Gosling does not
    /// change that setting.
    public var onHeartRate: ((Int, [Int]) -> Void)?

    /// Whether the strap should send its live heart rate (``onHeartRate``).
    /// Default true.
    ///
    /// The strap sends about one message a second for as long as this is on,
    /// day and night. Its stored history holds the same beats, so an app that
    /// only shows the number while it is open can switch this off in between.
    /// It takes effect at once on a live link and is remembered for the next
    /// one. Only the Bluetooth subscription changes: no command is sent, and
    /// history, events and battery readings keep arriving.
    public var wantsHeartRate = true {
        didSet {
            guard wantsHeartRate != oldValue else { return }
            applyHeartRateWish()
        }
    }

    /// The Heart Rate Measurement characteristic of this link, nil between links.
    var heartRateChar: CBCharacteristic?

    /// Called once per Device Information field as the DIS reads land:
    /// the model number, serial, firmware revision, hardware revision and
    /// manufacturer name arrive as five separate reads, and each one fires
    /// this with the accumulated ``DeviceInfo`` so far.
    /// ``DeviceInfo/model`` is ``StrapModel/unknown`` until enough has
    /// arrived (the model number is the deciding field).
    public var onDeviceInfo: ((DeviceInfo) -> Void)?

    /// Whether the strap reconnects by itself after a drop.
    ///
    /// The measured ``LinkEtiquette/reconnectCooldown`` (30 seconds: shorter
    /// cooldowns buy a link that accepts writes and answers nothing) is
    /// waited only when the dropped link was up for less than the cooldown,
    /// or never came up: that is the fast-cycle pattern it was measured for.
    /// If iOS is about to suspend the app during that wait, the connect goes
    /// out at once, because a wait does not survive suspension.
    /// A link that was up at least the cooldown reconnects immediately with
    /// a pending connect, which has no timeout and wakes a suspended app
    /// when the strap is back (see `ReconnectPolicy`).
    ///
    /// Default true. The reconnection re-runs the hello handshake, so
    /// ``onHello`` fires again on the fresh session. Set false to drive
    /// reconnection yourself from ``onDisconnect``.
    public var autoReconnect = true

    /// Whether every connect sets the strap's clock (SET_CLOCK + GET_CLOCK,
    /// when the hello reply arrives and before ``onHello``). Default true.
    ///
    /// Load-bearing on the test strap: an un-clocked 5.0 discards sensor
    /// data and its
    /// history offloads "succeed" with metadata only. The 8-byte payload is
    /// the hardware-validated 5/MG form. Set false to clock the strap
    /// yourself with ``setClock(to:)``.
    public var autoClockOnHello = true

    /// The history download that is running, nil when there is none.
    ///
    /// ``syncHistory()`` sets it. It goes back to nil when the session ends,
    /// just before the session's last event. A session you kept yourself
    /// stays readable after that.
    public internal(set) var historySession: HistorySync?

    /// The identifier of the strap this connection last had a link with, nil
    /// before the first one. It stays after a drop and after
    /// ``disconnect()``: read ``phase`` to know whether the link is up.
    public internal(set) var connectedIdentifier: String?

    /// What the strap said about itself on this link, read from the
    /// standard Device Information Service (0x180A) on every connect with
    /// plain GATT reads. A fresh value starts with every connect and the
    /// fields fill in as the reads land (``onDeviceInfo`` fires per
    /// field); nil between connects and after a drop.
    public internal(set) var deviceInfo: DeviceInfo?

    /// The strap's state of charge in percent, from the standard Battery
    /// service (0x180F, Battery Level 0x2A19), read and subscribed on every
    /// connect with plain GATT reads. nil until the first read lands, and
    /// nil again after a disconnect. The hello carries a battery figure too
    /// (``Hello/batteryPercent``) but only once per connect; this one keeps
    /// updating during the link.
    public internal(set) var batteryLevel: Int?

    /// Called on every Battery Level read and every notification (0x2A19):
    /// the current state of charge in percent, 0 to 100.
    public var onBatteryLevel: ((Int) -> Void)?

    /// Called for every line of text the debug console emits. The channel is
    /// internal by design: users get the console's knowledge baked into the
    /// harness, not the channel itself (see `Console`). Dogfood apps that
    /// want to watch the strap think out loud may listen.
    public var onConsoleLine: ((String) -> Void)?

    /// Called for the harness's own diagnostics, one line of text each: the
    /// commands sent, refused writes and subscriptions, reconnects. Dogfood
    /// apps log this into their strap log; apps that don't set it simply hear
    /// nothing. What an app should act on is on ``onLinkProblem``.
    public var onLog: ((String) -> Void)?

    // MARK: Connection lifecycle

    /// Where the connection is in its life: what to render right now.
    ///
    /// Apps drive their UI from this instead of guessing from silence:
    /// "Connecting..." on `.connecting`, the strap's screen on
    /// `.connected`, "Reconnecting in Ns..." on `.reconnecting`, the
    /// error on `.failed`, "Tap to connect" on `.disconnected`.
    ///
    /// The phase is also readable at any moment as ``phase``, so a screen
    /// that appears mid-connection renders correctly without waiting for
    /// the next transition.
    public enum ConnectionPhase: Equatable, Sendable {
        /// Nothing is connecting. The state before ``connect(to:)`` and
        /// after ``disconnect()``.
        case disconnected
        /// ``connect(to:)`` was called, or a drop is being repaired;
        /// CoreBluetooth is working toward the peripheral (scan, cache
        /// lookup, or the link itself). Also while Bluetooth is off: the
        /// connect goes out when it is back (``onPowerChange``).
        case connecting
        /// The GATT link is up. The hello handshake follows automatically;
        /// ``onHello`` is the moment the strap's identity is known, and
        /// ``onLinkProblem`` says so when it cannot come.
        case connected
        /// The link dropped, it was up for less than the measured reconnect
        /// cooldown (``LinkEtiquette/reconnectCooldown``, 30s), and the
        /// cooldown is running before the reconnect. The associated value is
        /// the seconds until the reconnect fires (sooner when iOS is about to
        /// suspend the app). A link that was up at least
        /// the cooldown reconnects at once instead (no `reconnecting`
        /// phase; see `ReconnectPolicy`). Only when ``autoReconnect`` is
        /// true; a drop with it false is just ``disconnected`` with the
        /// error on ``onDisconnect``.
        case reconnecting(after: TimeInterval)
        /// The connect attempt failed outright (no answer, peripheral
        /// gone) and no retry is due: ``autoReconnect`` is false, a
        /// deliberate ``disconnect()`` is in effect, or there is no
        /// peripheral left to retry with. Also when Bluetooth is not allowed
        /// for the app, or missing. The associated value is the
        /// error's description. While ``autoReconnect`` is true a failed
        /// attempt schedules a retry after the measured cooldown instead
        /// (see `ReconnectPolicy/retriesFailedConnect`); this phase is
        /// only reached when that retry is not due.
        case failed(String)
    }

    /// Where the connection is right now. Same values ``onPhase`` reports.
    public private(set) var phase: ConnectionPhase = .disconnected

    /// Called on every phase transition, in order, on the main actor.
    /// Set this before ``connect(to:)`` to catch the first transition.
    public var onPhase: ((ConnectionPhase) -> Void)?

    // MARK: Link problems

    /// Why a link that is up is of no use for the strap's own commands.
    ///
    /// The link stays up in every case: live heart rate, battery and device
    /// information use standard services that keep working. New cases may
    /// follow, so give a `switch` a `default`.
    public enum LinkProblem: Equatable, Sendable {
        /// The strap wants a paired link and this one is not, so it answers
        /// no command and ``Strap/onHello`` does not come.
        ///
        /// Ask the user to tap the strap firmly, over and over, until its
        /// lights flash blue, and connect while they flash (``Strap/disconnect()``,
        /// then ``Strap/connect(to:)``). The strap keeps one pairing: the
        /// phone or computer it was paired with before has to pair again.
        ///
        /// Reported once per link. Gosling tries again twice on the same link,
        /// 10 seconds apart, in case the pairing completes meanwhile;
        /// ``Strap/onHello`` tells you that it did.
        case pairingNeeded
        /// The strap refused a subscription on its own service for another
        /// reason. The text names the channel and the error. What that channel
        /// carries does not arrive on this link.
        case subscriptionRefused(String)
        /// The strap's own service or its command channel could not be found.
        /// The text says what went wrong.
        case serviceUnavailable(String)
        /// One of the failures ``StrapError`` names. Today only
        /// ``StrapError/silentStrap``: three hellos in 30 seconds
        /// brought no usable answer. Time in which a history sync runs does not count,
        /// because no hello goes out then. A late answer still arrives on
        /// ``Strap/onHello``.
        case strapError(StrapError)
        /// ``Strap/renewLink()`` could not make sure that the old link was
        /// gone, so this one may be the same link with the same trouble.
        ///
        /// Another app on this device that is connected to the strap keeps the
        /// link up: ask the user to close it. Switching Bluetooth off and on
        /// ends the link for certain.
        case linkNotRenewed
    }

    /// Called when the link is up but the strap's own service does not work on
    /// it, on the main actor. Without this, such a link looks like a healthy
    /// one that never says hello.
    ///
    /// Gosling does not drop the link for it. To start over, call
    /// ``disconnect()`` and, after ``LinkEtiquette/reconnectCooldown``,
    /// ``connect(to:)``.
    public var onLinkProblem: ((LinkProblem) -> Void)?

    /// Called when Bluetooth itself changes state: switched off or on, not
    /// allowed for this app, restarting. The first ``connect(to:)``, and the first
    /// one after a ``disconnect()``, also brings one call with the state it
    /// finds. A ``connect(to:)`` after a drop does not, because Gosling was
    /// still following the state.
    ///
    /// Gosling does the rest: a live link ends with ``onDisconnect``, and once
    /// Bluetooth is on again it connects. With ``autoReconnect`` false at that
    /// moment it only does so for a ``connect(to:)`` of yours that has not led
    /// to a link yet, never to repair a link that dropped.
    public var onPowerChange: ((CBManagerState) -> Void)?

    // MARK: Bonding

    /// The bond state with this strap: whether iOS and the strap share
    /// encryption keys.
    ///
    /// **The strap's own service needs a paired link.** On an unpaired one it
    /// refuses the first subscription with "Encryption is insufficient"
    /// (`CBATTError.insufficientEncryption`; an MG and a Mac, 2026-12-29).
    /// Putting the strap in pairing mode (tap it firmly over and over until
    /// its lights flash blue) and connecting while it flashes lets the system
    /// pair. The strap keeps one pairing, so the phone or computer it was
    /// paired with before has to pair again. The standard heart rate,
    /// battery and device information services answer without pairing.
    /// ``onLinkProblem`` reports the refusal as ``LinkProblem/pairingNeeded``.
    ///
    /// CoreBluetooth exposes no bond query: `CBPeripheral.state` says only
    /// connected, and the headers' only bond-adjacent signal is the
    /// `peerRemovedPairingInformation` error (checked against the macOS
    /// 27.2 SDK). Gosling therefore reports `.unbonded` on every connect,
    /// paired or not: read it as "connected, pairing not known". `.bonded`
    /// is reserved and never reported today.
    public enum BondState: Equatable, Sendable {
        /// Not connected yet. Before the first ``connect(to:)``.
        case unknown
        /// Connected. Whether the link is paired is not known, because
        /// CoreBluetooth has no query for it.
        case unbonded
        /// Paired: the link is encrypted with shared keys. Reserved, never
        /// reported today.
        case bonded
    }

    /// The bond state right now. Same values ``onBondChange`` reports.
    public private(set) var bondState: BondState = .unknown

    /// Called when the bond state changes, on the main actor.
    public var onBondChange: ((BondState) -> Void)?

    // MARK: Transport state
    //
    // Internal, not public API: the connection logic in Strap+Link.swift,
    // the delegate plumbing in Strap+CoreBluetooth.swift and the command senders in
    // Strap+Commands.swift read and write this state directly.

    var manager: CBCentralManager?
    var peripheral: CBPeripheral?
    var writeChar: CBCharacteristic?
    var helloSent = false
    /// What is known about this link's hello, and what to do without an answer.
    var handshake = HelloHandshake()
    /// Runs while the hello waits for its answer.
    var helloTimer: Timer?
    /// When ``helloTimer`` was started.
    var helloTimerStartedAt = ContinuousClock.now
    /// The wait for a hello answer. A variable only so tests need not wait.
    var helloAnswerTimeout = HelloHandshake.answerTimeout

    /// Stands in for CoreBluetooth in tests, nil in an app (`StrapRadio`).
    weak var testRadio: StrapRadio?
    var radio: StrapRadio { testRadio ?? self }

    /// Whether this link has already been clocked. The strap can answer
    /// hello twice in one connect (a second client on the same link asks
    /// too), and each answer used to clock it again.
    var clockedThisLink = false
    /// The clock is due, and waits for the running history session to end
    /// (``sendHeldClock()``).
    var clockHeld = false

    /// Whether a hello reply should clock the strap now: once per link,
    /// and only with ``autoClockOnHello`` on. Marks the link clocked.
    func claimAutoClock() -> Bool {
        guard autoClockOnHello, !clockedThisLink else { return false }
        clockedThisLink = true
        return true
    }
    /// True while the reconnect cooldown runs, or a renewal waits for the old
    /// link to go.
    var reconnectScheduled = false
    /// The ``renewLink()`` under way, nil outside one.
    var renewal: Renewal?
    /// The connect of a renewal went out without proof that the old link was
    /// gone. Reported when the link comes up.
    var renewalUnproven = false
    /// Whether an ECG session was started on this link and not stopped.
    var ecgRunning = false
    /// Keeps the app awake during the cooldown, nil outside it.
    var cooldownHold: BackgroundHold?
    var manuallyDisconnected = false
    /// Whether the app wants a link: from ``connect(to:)`` until
    /// ``disconnect()``, or until a link or attempt ended and no reconnect is
    /// due. Bluetooth coming back only connects while this is true.
    var wantsLink = false
    /// Whether ``wantsLink`` is about repairing a dropped link, and not about a
    /// ``connect(to:)`` that has not led to one yet. Only the first depends on
    /// ``autoReconnect``.
    var isRepair = false
    /// Whether to go on connecting, given ``autoReconnect`` as it is now.
    var mayGoOnConnecting: Bool { autoReconnect || !isRepair }
    /// When the watchdog's timer should fire. A timer that fires much later was
    /// held up by a suspended app.
    var connectWatchdogDue = ContinuousClock.now
    /// Bluetooth went away under a link or an attempt, so one late callback
    /// about that may still come, even when Bluetooth is back.
    var lateDropPossible = false
    /// What the central manager last said about Bluetooth.
    var bluetoothState: CBManagerState = .unknown
    /// Bumped by ``connect(to:)``, ``disconnect()`` and every start and cancel
    /// of a cooldown. Two readers: a cooldown captures it and does nothing
    /// once it is stale (`ReconnectPolicy.delayedReconnectMayAct`), and code
    /// that called out to the app compares it afterwards, because the app may
    /// have called ``connect(to:)`` or ``disconnect()`` in the callback.
    var connectionGeneration = 0
    /// The ackParams of the history bursts that sessions refused as damaged
    /// (see ``HistorySync``'s burstDamaged). The next ``syncHistory()``
    /// passes them to its session, which treats the same burst damaged again
    /// as normal (acked) instead of refusing it for ever. One is removed when
    /// it is acked in a session that frees its records, and all are when
    /// ``connect(to:)`` names another strap: its positions mean other records.
    var refusedBursts: Set<[UInt8]> = []
    /// The bookmark a ``HistorySync/keepsRecords`` session could not put back,
    /// or not confirm. The next such session does it. Cleared for another
    /// strap, and once an ordinary session has acked: that frees records.
    var owedBookmark: HistoryBookmark?
    var wantedIdentifier: String?
    var wantedPeripheral: CBPeripheral?
    /// When this link came up, nil between links. The drop handler measures
    /// the link's lifetime from it to decide the reconnect policy
    /// (`ReconnectPolicy`): a link that was up at least the cooldown
    /// reconnects at once, a short-lived one waits.
    /// On a clock that keeps counting while the device sleeps and does not
    /// follow changes of the wall clock.
    var linkUpAt: ContinuousClock.Instant?
    /// True while the current link came back from an iOS state restoration
    /// rather than a fresh connect. Restored subscriptions can be stale
    /// (claiming notifying while delivering nothing), so the subscription
    /// pass uses ``NotifyPlan`` on it: one off-then-on cycle per notifying
    /// characteristic.
    var restoredLink = false
    /// The command writes, one under way at a time: ``CommandWriteQueue``
    /// retries only a refused payload (issue #3), and does so before the next
    /// command goes out. Reset wherever the link is torn down.
    var commandWrites = CommandWriteQueue()
    /// Runs while a command write waits for its answer.
    var writeTimer: Timer?
    var nextSeq: UInt8 = 0
    /// Frames that arrived on a frame channel but failed the parse (bad CRC,
    /// length mismatch, unknown type or routing). Counted and preview-logged
    /// so "never arrived" stays distinguishable from "arrived but rejected".
    var droppedFrames = 0
    /// Per-characteristic reassembly buffers. Frames longer than the ATT MTU
    /// (the raw stream's ~1.2 KB type-0x2B records at MTU 247) arrive as
    /// several notifications; each characteristic's fragments are stitched
    /// here into whole frames before the parser sees them. Kept per-channel
    /// so interleaved notifications on different characteristics cannot
    /// splice into each other.
    var fragmentBuffers: [CBUUID: FrameAccumulator] = [:]

    /// When the current connect attempt was issued, nil when nothing is
    /// pending. The stuck-connect watchdog measures from it
    /// (``ReconnectPolicy/stallCheck(pendingFor:timeout:)``); set by ``markConnectIssued`` on
    /// every path that issues a connect, cleared whenever the attempt ends
    /// (answered, failed, dropped or cancelled).
    /// The same clock as ``linkUpAt``.
    var connectIssuedAt: ContinuousClock.Instant?
    /// The watchdog's one-shot timer, armed by ``markConnectIssued``.
    var connectWatchdog: Timer?
    /// Set while a watchdog cancel is in flight, so the `didFailToConnect`
    /// or `didDisconnectPeripheral` CoreBluetooth fires for OUR cancel is
    /// recognised (``ReconnectPolicy/isOurWatchdogCancel``) and answered
    /// with a re-issued connect, not logged or scheduled as a strap
    /// failure. One use: the callback that
    /// consumes it clears it, and `markConnectIssued` clears it on every
    /// new attempt, so a flag left set by a cancel that never answered
    /// cannot swallow a later genuine failure.
    var watchdogCancelInFlight = false
    /// How long a connect attempt may sit pending before the watchdog
    /// cancels it and re-issues a fresh pending connect at once. `0`
    /// disables the watchdog. A new value also counts for the attempt that is
    /// already pending, measured from when that one began.
    /// Default ``LinkEtiquette/connectStallTimeout``.
    public var connectStallTimeout: TimeInterval = LinkEtiquette.connectStallTimeout {
        didSet { armConnectWatchdog() }
    }

    /// Connects to a strap found by ``StrapBrowser``.
    ///
    /// Works whenever nothing is going on: at the start, after
    /// ``disconnect()``, after a drop with ``autoReconnect`` off, and after
    /// ``ConnectionPhase/failed(_:)``. While this strap is already connected,
    /// connecting or waiting to reconnect, the call does nothing. Naming
    /// ANOTHER strap meanwhile ends the current link first, exactly like
    /// ``disconnect()``, and then connects to the new one.
    ///
    /// When you call this again from inside a callback of that disconnect, the
    /// outer call wins: it is the strap you were changing to. Once ``phase``
    /// goes to ``ConnectionPhase/connecting`` for the new strap, a call for yet
    /// another one is a change of mind and wins.
    ///
    /// - Parameter identifier: the ``StrapDevice/identifier`` from the scan.
    ///   The browser keeps its own peripheral objects, so the identifier is
    ///   what survives between a scan and a connect.
    public func connect(to identifier: String) {
        // .failed can go together with a wish that is still open (Bluetooth
        // not allowed): trying again is what the app asks for then.
        if wantsLink, !phase.isFailed {
            if identifier == wantedIdentifier {
                isRepair = false // from now on the app asks for it as well
                return
            }
            disconnect()
            // A callback of that disconnect may have called connect(to:)
            // itself. This call goes on, so it has to leave that one too,
            // without callbacks or the two could take turns for ever.
            if wantsLink { endConnection() }
        }
        cancelCooldown()
        connectionGeneration += 1
        // A deliberate disconnect() is over: this connect wants the link,
        // and auto-reconnect must be able to follow a drop again.
        manuallyDisconnected = false
        wantsLink = true
        isRepair = false
        if identifier != wantedIdentifier {
            refusedBursts = []
            owedBookmark = nil
            lateDropPossible = false // callbacks of the old strap are ignored anyway
        }
        wantedIdentifier = identifier
        forgetPeripherals()
        let generation = connectionGeneration
        setPhase(.connecting)
        guard generation == connectionGeneration else { return }
        radio.radioOpen()
        // A new manager reports its state by itself. One that was kept since
        // the last link does not, so go by what it said last.
        if bluetoothState != .unknown { followBluetooth() }
    }

    /// Sends a command to the strap, framed and CRC'd.
    ///
    /// Internal on purpose: the public surface is the curated methods
    /// only (``armRealtimeHR()``, ``disarmRealtimeHR()``,
    /// ``armRawStream(members:)``,
    /// ``toggleLiveSteps(on:)``, ``syncHistory()``, the alarm and haptic
    /// commands, ``setClock(to:)``, the ECG commands
    /// ``selectEcgWrist(_:)``, ``setEcgFiltered(on:)``,
    /// ``setEcgRawSave(on:)``, ``controlEcg(_:)``,
    /// ``abortHistoricalTransmits()``), so nothing destructive or
    /// memory-writing is reachable from an app. The harness's own tools
    /// call this directly.
    ///
    /// The commands go out one at a time, in the order of the calls
    /// (``CommandWriteQueue``).
    ///
    /// - Returns: the sequence number assigned to this command, so the reply
    ///   can be matched. Nil when nothing is connected.
    @discardableResult
    func send(command: UInt8, params: [UInt8] = [], seq: UInt8? = nil) -> UInt8? {
        guard radio.radioCanWrite else {
            // Never silent: an app whose command vanished needs a line saying
            // which half of the channel was missing.
            onLog?("command 0x\(String(command, radix: 16, uppercase: true)) not sent: \(peripheral == nil ? "no peripheral" : "command channel not ready")")
            return nil
        }
        let useSeq = seq ?? nextSeq
        nextSeq = nextSeq &+ 1
        let frame = Frame.build(command: command, params: params, seq: useSeq)
        // Before the log line: a command sent from inside onLog must not
        // overtake this one, and a disconnect() there must not leave it behind.
        writeCommand(Data(frame))
        onLog?("→ command 0x\(String(command, radix: 16, uppercase: true)) seq \(useSeq)"
            + (params.isEmpty ? "" : " [\(params.map { String($0, radix: 16, uppercase: true) }.joined(separator: " "))]")
            + " (\(frame.count) bytes)")
        return useSeq
    }

    /// Disconnects and releases the manager. No auto-reconnect follows this
    /// one, and ``onDisconnect`` is not called; the caller asked to be done.
    ///
    /// Commands still waiting for their turn are dropped with the link. When
    /// the last one matters, wait for its reply before you call this.
    public func disconnect() {
        endConnection()
        let generation = connectionGeneration
        historySession?.endForLostLink()
        guard generation == connectionGeneration else { return }
        setPhase(.disconnected)
    }

    /// Drops the link and makes a new one to the same strap, for a link that
    /// is up but no longer delivers something.
    ///
    /// Seen once, on a 5.0 (2026-12-31): after two drops within a minute the
    /// strap was connected, answered commands and gave its history, but sent
    /// no live heart rate, neither on ``onHeartRate`` nor after
    /// ``armRealtimeHR()``. Subscribing again did not help, nor did a restart
    /// of the app that got the same link back from iOS. A new link did, at once.
    ///
    /// Gosling cannot tell such a link from a strap that is not worn, so when
    /// to call this is up to your app: heart rate stays away for some 20
    /// seconds while the strap is worn and somebody looks at the screen. When
    /// a new link does not help, wait minutes before the next one.
    ///
    /// ``phase`` goes to ``ConnectionPhase/connecting`` and back to
    /// ``ConnectionPhase/connected``, and ``onHello`` comes again.
    /// ``onDisconnect`` is not called, and it works with ``autoReconnect`` off
    /// too. Commands still waiting for their turn are dropped, and a live
    /// stream you armed has to be armed again.
    ///
    /// Prefer it to ``disconnect()`` and ``connect(to:)`` with a pause of your
    /// own: iOS can suspend the app in that pause, and then nothing is left
    /// that brings the strap back. Without a pause, the system may hand back
    /// the link you wanted to get rid of. Gosling connects once the system
    /// holds no connection to the strap any more. When that has not
    /// happened after 10 seconds, or iOS is about to suspend the app, it
    /// connects all the same and reports ``LinkProblem/linkNotRenewed``.
    ///
    /// - Returns: false when nothing was done: no link is up, it has been up
    ///   for less than ``LinkEtiquette/reconnectCooldown``, a history sync is
    ///   running, or an ECG session was started with ``controlEcg(_:)`` and
    ///   not stopped.
    @discardableResult
    public func renewLink() -> Bool {
        guard ReconnectPolicy.mayRenew(linkLifetime: linkUpAt.map(Self.seconds(since:)),
                                       historyRunning: historySession.map { !$0.finished } ?? false,
                                       ecgRunning: ecgRunning) else { return false }
        startRenewal()
        return true
    }

    /// Everything ``disconnect()`` does except telling the app.
    private func endConnection() {
        manuallyDisconnected = true
        wantsLink = false
        // Invalidates a running cooldown, and tells code that is calling out
        // to the app right now that the connection is no longer its own.
        cancelCooldown()
        renewalUnproven = false
        connectionGeneration += 1
        clearConnectWatchdog()
        radio.radioCancel()
        radio.radioClose()
        bluetoothState = .unknown
        lateDropPossible = false
        forgetPeripherals()
        clearLinkReceiveState()
        deviceInfo = nil
        batteryLevel = nil
        linkUpAt = nil
        restoredLink = false
    }

    /// Clears the per-link receive state that must not survive the link:
    /// half a frame splicing into the next session (``fragmentBuffers``),
    /// the characteristics (they belong to the old peripheral), the command
    /// queue, and the hello and clock marks. Called when a link ends, however
    /// it ends, and again before the next one starts.
    @MainActor func clearLinkReceiveState() {
        writeChar = nil
        heartRateChar = nil
        commandWrites.reset()
        writeTimer?.invalidate()
        writeTimer = nil
        fragmentBuffers = [:]
        helloSent = false
        handshake = HelloHandshake()
        helloTimer?.invalidate()
        helloTimer = nil
        clockedThisLink = false
        ecgRunning = false
        clockHeld = false
    }

    /// Writes a line to ``onLog``.
    ///
    /// - Returns: false when the app called ``connect(to:)`` or
    ///   ``disconnect()`` in there. The connection is then no longer the
    ///   caller's to touch. A line that is the last thing a method does needs
    ///   no check and goes to ``onLog`` directly.
    func log(_ line: String) -> Bool {
        let generation = connectionGeneration
        onLog?(line)
        return generation == connectionGeneration
    }

    /// Moves ``phase`` and reports the change. No-op when the phase is
    /// unchanged, so repeated delegate callbacks cannot fire duplicates.
    func setPhase(_ new: ConnectionPhase) {
        guard phase != new else { return }
        phase = new
        onPhase?(new)
    }

    /// Moves ``bondState`` and reports the change (same no-op-when-equal
    /// rule as ``setPhase``).
    func setBond(_ new: BondState) {
        guard bondState != new else { return }
        bondState = new
        onBondChange?(new)
    }

    /// Reports the bond state once the link is up. CoreBluetooth gives no
    /// bond query (see ``BondState``), so a connected link always reports
    /// `.unbonded`. Cheap enough to call from every notification.
    func refreshBond() {
        guard let peripheral, peripheral.state == .connected else { return }
        setBond(.unbonded)
    }
}

extension Strap.ConnectionPhase {
    var isFailed: Bool {
        if case .failed = self { return true }
        return false
    }
}
