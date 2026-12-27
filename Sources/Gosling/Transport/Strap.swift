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
///    ``Hello``.
/// 4. Every later frame, in either direction, arrives on ``onFrame``.
///
/// # Threading
///
/// The central manager is created on the main queue (CoreBluetooth's default
/// when the queue argument is nil), so the whole class is main-actor
/// isolated: callbacks arrive on main, state is main-state, no locking.
///
/// # Files
///
/// The transport lives in five files: this one (the connection type and its
/// state), `StrapBrowser.swift` (scanning), `Strap+Commands.swift` (the
/// command senders: arm, clock, history, console), `Strap+Ecg.swift` (the
/// ECG commands) and `Strap+CoreBluetooth.swift` (the delegate plumbing).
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

    /// The fixed 16-byte hello frame every session opens with, byte for
    /// byte: SOF, revision, length 8,
    /// routing app->strap, header CRC, then payload 23 00 91 03 (command,
    /// seq 0, hello, param 3 = "give me the revision-3 hello with lock
    /// info").
    public static let clientHello: [UInt8] = [
        0xAA, 0x01, 0x08, 0x00, 0x00, 0x01, 0xE6, 0x71,
        0x23, 0x00, 0x91, 0x03, 0x2D, 0x35, 0x90, 0x62,
    ]

    /// Called when the hello reply parses. The strap's whole identity in one
    /// shot: serial, firmware, battery, lock state.
    public var onHello: ((Hello) -> Void)?

    /// Called for every frame that arrives after the hello.
    public var onFrame: ((Frame) -> Void)?

    /// Called when the link drops, for any reason. Fires on every drop,
    /// including drops the harness then reconnects from; ``autoReconnect``
    /// decides whether a reconnect follows.
    public var onDisconnect: ((Error?) -> Void)?

    /// Called when the strap REFUSES an acknowledged write. The strap sometimes
    /// rejects the write-response type on a perfectly healthy link (measured:
    /// the dogfood phone's hello write), and `send(command:params:seq:)`
    /// retries the refused bytes fire-and-forget. This fires so a dogfood app
    /// can see the refusals instead of guessing at silence.
    public var onWriteRefusal: ((Error?) -> Void)?

    /// Called for every live heart-rate sample on the STANDARD heart-rate
    /// profile (0x2A37): the bpm, plus any R-R intervals in milliseconds
    /// (empty when the sample carried none).
    ///
    /// This source needs nothing armed: the strap sends it over the standard
    /// Bluetooth Heart Rate service, unbonded and at ~1 Hz. The other live
    /// source is ``RealtimeSample``, after ``armRealtimeHR()``.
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
    /// A link that was up at least the cooldown reconnects immediately with
    /// a pending connect, which has no timeout and wakes a suspended app
    /// when the strap is back (see `ReconnectPolicy`).
    ///
    /// Default true. The reconnection re-runs the hello handshake, so
    /// ``onHello`` fires again on the fresh session. Set false to drive
    /// reconnection yourself from ``onDisconnect``.
    public var autoReconnect = true

    /// Whether every connect ends with the strap's clock being set (SET_CLOCK
    /// + GET_CLOCK, right after the hello reply). Default true.
    ///
    /// Load-bearing on the test strap: an un-clocked 5.0 discards sensor
    /// data and its
    /// history offloads "succeed" with metadata only. The 8-byte payload is
    /// the hardware-validated 5/MG form. Set false to clock the strap
    /// yourself with ``setClock(to:)``.
    public var autoClockOnHello = true

    /// The live historical-offload session, nil when no drain is running.
    /// The setter is internal: ``syncHistory()`` in Strap+Commands.swift is
    /// what assigns it.
    public internal(set) var historySession: HistorySync?

    /// The connected peripheral's identifier, once connected. The setter is
    /// internal: the delegate plumbing in Strap+CoreBluetooth.swift assigns it.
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

    /// Called for the harness's own diagnostics: write refusals on descriptor
    /// (subscribe) writes, where the refusal names the characteristic whose
    /// notify never started. Dogfood apps log this into their strap log; apps
    /// that don't set it simply hear nothing.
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
        /// ``connect(to:)`` was called; CoreBluetooth is working toward
        /// the peripheral (scan, cache lookup, or the link itself).
        case connecting
        /// The GATT link is up. The hello handshake follows automatically;
        /// ``onHello`` is the moment the strap's identity is known.
        case connected
        /// The link dropped, it was up for less than the measured reconnect
        /// cooldown (``LinkEtiquette/reconnectCooldown``, 30s), and the
        /// cooldown is running before the reconnect. The associated value is
        /// the seconds until the reconnect fires. A link that was up at least
        /// the cooldown reconnects at once instead (no `reconnecting`
        /// phase; see `ReconnectPolicy`). Only when ``autoReconnect`` is
        /// true; a drop with it false is just ``disconnected`` with the
        /// error on ``onDisconnect``.
        case reconnecting(after: TimeInterval)
        /// The connect attempt failed outright (no answer, peripheral
        /// gone) and no retry is due: ``autoReconnect`` is false, a
        /// deliberate ``disconnect()`` is in effect, or there is no
        /// peripheral left to retry with. The associated value is the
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

    // MARK: Bonding

    /// The bond state with this strap: whether iOS and the strap share
    /// encryption keys.
    ///
    /// The strap works UNBONDED in every capture (the live HR profile is
    /// one too), so `.unbonded` is the normal, working state, not a fault.
    ///
    /// CoreBluetooth exposes no bond query: `CBPeripheral.state` says only
    /// connected, and the headers' only bond-adjacent signal is the
    /// `peerRemovedPairingInformation` error (checked against the macOS
    /// 27.2 SDK). gosling therefore reports `.unbonded` on every connect,
    /// which is the measured state, and `.bonded` is reserved for a link
    /// iOS upgrades after a pairing the strap demands, which no capture
    /// has required yet.
    public enum BondState: Equatable, Sendable {
        /// Not connected yet. Before the first ``connect(to:)``.
        case unknown
        /// Connected without pairing. The strap's measured default: it
        /// runs unbonded in every capture, and no iOS bond query exists to
        /// contradict that.
        case unbonded
        /// Paired: the link is encrypted with shared keys. Reserved; no
        /// capture has demanded pairing yet.
        case bonded
    }

    /// The bond state right now. Same values ``onBondChange`` reports.
    public private(set) var bondState: BondState = .unknown

    /// Called when the bond state changes, on the main actor.
    public var onBondChange: ((BondState) -> Void)?

    // MARK: Transport state
    //
    // Internal, not public API: the delegate plumbing in
    // Strap+CoreBluetooth.swift and the command senders in
    // Strap+Commands.swift read and write this state directly.

    var manager: CBCentralManager?
    var peripheral: CBPeripheral?
    var writeChar: CBCharacteristic?
    var consoleInChar: CBCharacteristic?
    /// Console writes awaiting their acknowledgement, in order. CoreBluetooth
    /// delivers write callbacks in order, so the queue's head is always the
    /// write that just completed.
    var pendingConsoleWrites: [Data] = []
    var helloSent = false

    /// Whether this link has already been clocked. The strap can answer
    /// hello twice in one connect (a second client on the same link asks
    /// too), and each answer used to clock it again.
    var clockedThisLink = false

    /// Whether a hello reply should clock the strap now: once per link,
    /// and only with ``autoClockOnHello`` on. Marks the link clocked.
    func claimAutoClock() -> Bool {
        guard autoClockOnHello, !clockedThisLink else { return false }
        clockedThisLink = true
        return true
    }
    var reconnectScheduled = false
    var manuallyDisconnected = false
    /// Bumped by ``disconnect()``. A delayed reconnect captures the
    /// generation it was scheduled at and checks it before acting
    /// (`ReconnectPolicy.delayedReconnectMayAct`): one scheduled before a
    /// deliberate disconnect must not fire into the fresh connection
    /// ``connect(to:)`` then builds, which clears ``manuallyDisconnected``.
    var connectionGeneration = 0
    /// The ackParams of the last history burst a session refused as damaged
    /// (see ``HistorySync``'s burstDamaged). The next ``syncHistory()``
    /// passes them to its session, which treats the same burst damaged again
    /// as normal (acked) instead of refusing it for ever. Cleared when a
    /// burst with those params is acked, or arrives undamaged.
    var refusedBurstAckParams: [UInt8]?
    var wantedIdentifier: String?
    var wantedPeripheral: CBPeripheral?
    /// When this link came up, nil between links. The drop handler measures
    /// the link's lifetime from it to decide the reconnect policy
    /// (`ReconnectPolicy`): a link that was up at least the cooldown
    /// reconnects at once, a short-lived one waits.
    var linkUpAt: Date?
    /// True while the current link came back from an iOS state restoration
    /// rather than a fresh connect. Restored subscriptions can be stale
    /// (claiming notifying while delivering nothing), so the subscription
    /// pass uses ``NotifyPlan`` on it: one off-then-on cycle per notifying
    /// characteristic.
    var restoredLink = false
    /// The command writes awaiting their acknowledgement, in send order:
    /// ``CommandWriteQueue`` lets `didWriteValueFor` retry only the payload
    /// a callback refused, instead of re-sending the last command on every
    /// callback (issue #3). Reset wherever the link is torn down.
    var commandWrites = CommandWriteQueue()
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
    /// (``ReconnectPolicy/connectStalled``); set by ``markConnectIssued`` on
    /// every path that issues a connect, cleared whenever the attempt ends
    /// (answered, failed, dropped or cancelled).
    var connectIssuedAt: Date?
    /// The watchdog's one-shot timer, armed by ``markConnectIssued``.
    var connectWatchdog: Timer?
    /// Set while a watchdog cancel is in flight, so the `didFailToConnect`
    /// or `didDisconnectPeripheral` CoreBluetooth fires for OUR cancel is
    /// recognised (``ReconnectPolicy/isOurWatchdogCancel``) and answered
    /// with a re-issued connect, not logged or scheduled as a strap
    /// failure (``Strap+CoreBluetooth``). One use: the callback that
    /// consumes it clears it, and `markConnectIssued` clears it on every
    /// new attempt, so a flag left set by a cancel that never answered
    /// cannot swallow a later genuine failure.
    var watchdogCancelInFlight = false
    /// How long a connect attempt may sit pending before the watchdog
    /// cancels it and re-issues a fresh pending connect at once. `0`
    /// disables the watchdog.
    /// Default ``LinkEtiquette/connectStallTimeout``.
    public var connectStallTimeout: TimeInterval = LinkEtiquette.connectStallTimeout

    /// Connects to a strap found by ``StrapBrowser``.
    ///
    /// - Parameter identifier: the ``StrapDevice/identifier`` from the scan.
    ///   The browser keeps its own peripheral objects, so the identifier is
    ///   what survives between a scan and a connect.
    public func connect(to identifier: String) {
        guard manager == nil else { return }
        // A deliberate disconnect() is over: this connect wants the link,
        // and auto-reconnect must be able to follow a drop again.
        manuallyDisconnected = false
        self.wantedIdentifier = identifier
        // A peripheral object belongs to the manager that produced it; a
        // new manager must not inherit one from an earlier session.
        wantedPeripheral = nil
        setPhase(.connecting)
        #if os(iOS)
        // With a restore identifier, iOS remembers THIS manager: after the
        // system kills and relaunches the app, centralManager(_:
        // willRestoreState:) hands the strap back instead of the link
        // dying with the app. macOS has no state restoration and ignores it.
        if let restoreIdentifier {
            manager = CBCentralManager(delegate: self, queue: nil,
                                       options: [CBCentralManagerOptionRestoreIdentifierKey: restoreIdentifier])
        } else {
            manager = CBCentralManager(delegate: self, queue: nil)
        }
        #else
        manager = CBCentralManager(delegate: self, queue: nil)
        #endif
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
    /// - Returns: the sequence number assigned to this command, so the reply
    ///   can be matched. Nil when nothing is connected.
    @discardableResult
    func send(command: UInt8, params: [UInt8] = [], seq: UInt8? = nil) -> UInt8? {
        guard let peripheral, let writeChar else {
            // Never silent: an app whose command vanished needs a line saying
            // which half of the channel was missing.
            onLog?("command 0x\(String(command, radix: 16, uppercase: true)) not sent: \(peripheral == nil ? "no peripheral" : "command channel not ready")")
            return nil
        }
        let useSeq = seq ?? nextSeq
        nextSeq = nextSeq &+ 1
        let frame = Frame.build(command: command, params: params, seq: useSeq)
        commandWrites.sent(Data(frame))
        onLog?("→ command 0x\(String(command, radix: 16, uppercase: true)) seq \(useSeq)"
            + (params.isEmpty ? "" : " [\(params.map { String($0, radix: 16, uppercase: true) }.joined(separator: " "))]")
            + " (\(frame.count) bytes)")
        peripheral.writeValue(Data(frame), for: writeChar, type: .withResponse)
        return useSeq
    }

    /// Disconnects and releases the manager. No auto-reconnect follows this
    /// one; the caller asked to be done.
    public func disconnect() {
        manuallyDisconnected = true
        // Invalidate any delayed reconnect already in flight: it captured
        // this generation and must not act on a fresh connection once
        // ``connect(to:)`` clears the manual flag.
        connectionGeneration += 1
        reconnectScheduled = false
        clearConnectWatchdog()
        if let peripheral {
            manager?.cancelPeripheralConnection(peripheral)
        }
        // A pending delayed reconnect can keep the old manager alive for a
        // while; its late callbacks must not reach the next connection.
        manager?.delegate = nil
        manager = nil
        peripheral = nil
        clearLinkReceiveState()
        deviceInfo = nil
        batteryLevel = nil
        linkUpAt = nil
        restoredLink = false
        historySession?.noteLinkDropped()
        setPhase(.disconnected)
    }

    /// Clears the per-link receive state that must not survive the link:
    /// half a frame splicing into the next session (``fragmentBuffers``),
    /// the console channel and its pending writes (they belong to the old
    /// peripheral), the command queue, and the hello/clock marks. Called
    /// on a drop (the delegate) and on a deliberate ``disconnect()``.
    @MainActor func clearLinkReceiveState() {
        writeChar = nil
        consoleInChar = nil
        heartRateChar = nil
        pendingConsoleWrites = []
        commandWrites.reset()
        fragmentBuffers = [:]
        helloSent = false
        clockedThisLink = false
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
    /// bond query (see ``BondState``), and the strap runs unbonded in every
    /// capture, so a connected link reports `.unbonded`, the measured
    /// state. Cheap enough to call from every notification: iOS could
    /// upgrade the link after a pairing the strap demands.
    func refreshBond() {
        guard let peripheral, peripheral.state == .connected else { return }
        setBond(.unbonded)
    }
}