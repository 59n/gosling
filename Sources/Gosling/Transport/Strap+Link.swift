@preconcurrency import CoreBluetooth

/// What happens when a link comes up, fails or drops, when Bluetooth goes or
/// comes back, and while the hello waits for its answer. The CoreBluetooth
/// callbacks land here; no CoreBluetooth object is needed to run any of it, so
/// the tests do.
///
/// One rule holds everywhere: after calling out to the app, compare
/// ``connectionGeneration`` before touching the connection again. The app may
/// have called ``connect(to:)`` or ``disconnect()`` in its callback, and then
/// the connection belongs to that call. ``onLog`` is such a callback too;
/// ``log(_:)`` does the comparing for it.
extension Strap {
    // MARK: Connecting

    /// Leaves a connect pending on the target, from clean per-link state, and
    /// starts the stuck-connect watchdog. Every connect goes through here.
    func issueConnect() {
        clearLinkReceiveState()
        radio.radioConnect()
        markConnectIssued()
        setPhase(.connecting)
    }

    /// A link is up: fresh, or handed back by an iOS state restoration.
    ///
    /// - Parameter restored: the subscriptions iOS restored can be stale
    ///   (claiming notifying while delivering nothing), so such a link's
    ///   subscription pass runs the off-then-on cycle (`NotifyPlan`).
    func linkCameUp(restored: Bool) {
        cancelCooldown()
        clearConnectWatchdog()
        clearLinkReceiveState()
        lateDropPossible = false
        linkUpAt = .now
        restoredLink = restored
        deviceInfo = DeviceInfo()   // fresh DIS reading for this link
        batteryLevel = nil          // fresh battery for this link
        startHelloTimer()           // also covers a discovery that never answers
        radio.radioDiscover()
        let unproven = renewalUnproven
        renewalUnproven = false
        let generation = connectionGeneration
        setPhase(.connected)
        refreshBond()               // looks for itself whether the link is still there
        guard unproven, generation == connectionGeneration else { return }
        onLinkProblem?(.linkNotRenewed)
    }

    // MARK: Dropping and failing

    /// A connect attempt ended without a link.
    func connectFailed(_ error: Error?) {
        // The stuck-connect watchdog cancels its own pending attempt, and
        // CoreBluetooth answers that cancel with a failed-connect callback.
        // It is our cancel, not a strap failure: consume the flag once and
        // re-issue the connect (the one the watchdog issued may have raced the
        // cancel) instead of reporting a drop that never happened.
        if ReconnectPolicy.isOurWatchdogCancel(cancelInFlight: watchdogCancelInFlight, linkUp: linkUpAt != nil) {
            watchdogCancelInFlight = false
            reissueConnectAfterWatchdogCancel()
            return
        }
        // Bluetooth went away and this is the late word about it. When it is
        // back already, a new attempt is under way that this says nothing
        // about. Issued once more, because CoreBluetooth does not say which of
        // the two it means; on an attempt that is still pending it changes
        // nothing.
        if lateDropPossible {
            lateDropPossible = false
            // After a renewal this can be the word it did not wait for.
            if renewalUnproven, radio.radioLinkIsGone { renewalUnproven = false }
            if connectIssuedAt != nil { issueConnect() }
            return
        }
        // Bluetooth going away ended the attempt: it is held until power-on.
        // And during a cooldown nothing of ours is pending that could fail.
        guard !PowerPlan.isDown(bluetoothState), !reconnectScheduled else { return }
        renewalUnproven = false // whatever comes up after this is a new link
        clearConnectWatchdog()
        clearLinkReceiveState()
        guard reportDrop(error) else { return }
        let message = error?.localizedDescription ?? "connect failed"
        guard ReconnectPolicy.retriesFailedConnect(
            autoReconnect: autoReconnect,
            manuallyDisconnected: manuallyDisconnected,
            reconnectScheduled: reconnectScheduled,
            hasTarget: radio.radioHasTarget
        ) else {
            wantsLink = false
            setPhase(.failed(message))
            return
        }
        // No link ever came up, so there is no lifetime to measure: the
        // policy waits the cooldown before the next attempt.
        guard log("connect attempt failed (\(message)), retrying after the cooldown") else { return }
        scheduleReconnect()
    }

    /// The link dropped.
    func linkDropped(_ error: Error?) {
        guard linkUpAt != nil else {
            if renewal != nil {
                renewal?.dropSeen = true
                checkRenewal(generation: connectionGeneration)
                return
            }
            // The watchdog's cancel can answer as a disconnect too, and so can
            // an attempt that failed. Otherwise this is the late echo of a
            // drop that was handled when Bluetooth went away: once is enough.
            if watchdogCancelInFlight || lateDropPossible || connectIssuedAt != nil { connectFailed(error) }
            return
        }
        let lifetime = endLink()
        guard reportDrop(error) else { return }
        scheduleReconnect(linkLifetime: lifetime)
    }

    /// Clears everything that belonged to the link.
    ///
    /// - Returns: how long it was up, so the reconnect policy can tell a
    ///   fast-cycle drop (wait the cooldown) from a settled one (connect at
    ///   once, it survives suspension).
    @discardableResult
    private func endLink() -> TimeInterval? {
        let lifetime = linkUpAt.map(Self.seconds(since:))
        clearConnectWatchdog()
        clearLinkReceiveState()
        linkUpAt = nil
        restoredLink = false
        deviceInfo = nil
        batteryLevel = nil
        return lifetime
    }

    /// Tells the open history session and the app.
    ///
    /// - Returns: false when the app took over in the callback.
    private func reportDrop(_ error: Error?) -> Bool {
        // Before calling out, so that connect(to:) for the same strap works
        // inside onDisconnect when no reconnect of ours is coming.
        if !autoReconnect { wantsLink = false }
        let generation = connectionGeneration
        historySession?.endForLostLink()
        guard generation == connectionGeneration else { return false }
        onDisconnect?(error)
        return generation == connectionGeneration
    }

    /// The reconnect after a drop or a failed attempt. A link that was up at
    /// least the measured cooldown reconnects immediately with a pending
    /// connect (no timeout, survives app suspension); a short-lived link (or
    /// one that never came up) waits the cooldown first. See
    /// `ReconnectPolicy`.
    func scheduleReconnect(linkLifetime: TimeInterval? = nil) {
        guard !reconnectScheduled else { return }
        guard autoReconnect, !manuallyDisconnected else {
            wantsLink = false
            setPhase(.disconnected)
            return
        }
        guard radio.radioHasTarget else {
            wantsLink = false
            setPhase(.failed("link dropped with no peripheral to reconnect"))
            return
        }
        wantsLink = true
        isRepair = true
        switch ReconnectPolicy.step(linkLifetime: linkLifetime) {
        case .connectNow:
            if let lifetime = linkLifetime {
                guard log("link dropped after \(Int(lifetime))s up: connect left pending, it completes when the strap is back") else { return }
            }
            issueConnect()
        case .connectAfter(let wait):
            startCooldown(wait)
        }
    }

    // MARK: The cooldown

    /// Waits before the next connect. The first of these ends it: the timer,
    /// iOS about to suspend the app (`BackgroundHold`), or Bluetooth coming
    /// back (``cancelCooldown()``). The others then find a stale generation.
    private func startCooldown(_ wait: TimeInterval) {
        reconnectScheduled = true
        connectionGeneration += 1
        let generation = connectionGeneration
        cooldownHold = BackgroundHold(seconds: wait + 5) { [weak self] in
            self?.endCooldown(generation: generation)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
            // Runs on the main queue, the same queue everything here lives on.
            MainActor.assumeIsolated { self?.endCooldown(generation: generation) }
        }
        setPhase(.reconnecting(after: wait))
    }

    /// The cooldown scheduled at `generation` is over: connect.
    func endCooldown(generation: Int) {
        guard reconnectScheduled,
              ReconnectPolicy.delayedReconnectMayAct(scheduledGeneration: generation,
                                                     currentGeneration: connectionGeneration) else { return }
        cancelCooldown()
        guard mayGoOnConnecting else {
            wantsLink = false
            setPhase(.disconnected)
            return
        }
        issueConnect()
    }

    /// Ends a running cooldown or renewal without connecting.
    func cancelCooldown() {
        guard reconnectScheduled else { return }
        reconnectScheduled = false
        // The word about the link we dropped may still come.
        if let renewal, !renewal.dropSeen { lateDropPossible = true }
        renewal = nil
        connectionGeneration += 1
        cooldownHold?.release()
        cooldownHold = nil
    }

    // MARK: Renewing a link

    /// A ``renewLink()`` that waits for the old link to be gone.
    struct Renewal {
        var startedAt = ContinuousClock.now
        /// Whether the system told us that the link was dropped.
        var dropSeen = false
    }

    /// Drops the link on purpose and waits until it is gone. Runs as a
    /// cooldown, so all that ends one ends this too: Bluetooth going away,
    /// ``disconnect()``, ``connect(to:)``.
    func startRenewal() {
        let lifetime = endLink() ?? 0
        isRepair = false // the app asks for this link, whatever autoReconnect says
        renewalUnproven = false
        reconnectScheduled = true
        renewal = Renewal()
        connectionGeneration += 1
        let generation = connectionGeneration
        cooldownHold = BackgroundHold(seconds: ReconnectPolicy.renewalLimit + 5) { [weak self] in
            self?.endRenewal(generation: generation)
        }
        radio.radioCancel()
        checkRenewalLater(generation: generation)
        setPhase(.connecting)
        guard generation == connectionGeneration else { return }
        onLog?("renewing the link after \(Int(lifetime))s up")
    }

    private func checkRenewalLater(generation: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + ReconnectPolicy.renewalPoll) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.renewal != nil, generation == self.connectionGeneration else { return }
                self.checkRenewal(generation: generation)
                if self.renewal != nil, generation == self.connectionGeneration {
                    self.checkRenewalLater(generation: generation)
                }
            }
        }
    }

    /// Connects once the old link is gone, or when it takes too long.
    func checkRenewal(generation: Int) {
        guard let renewal, generation == connectionGeneration else { return }
        let gone = renewal.dropSeen && radio.radioLinkIsGone
        guard gone || Self.seconds(since: renewal.startedAt) >= ReconnectPolicy.renewalLimit else { return }
        endRenewal(generation: generation)
    }

    /// Leaves the connect pending. Also what iOS makes us do when it is about
    /// to suspend the app: an old link is better than none.
    func endRenewal(generation: Int) {
        guard let renewal, generation == connectionGeneration else { return }
        renewalUnproven = !(renewal.dropSeen && radio.radioLinkIsGone)
        endCooldown(generation: generation)
    }

    // MARK: Bluetooth power

    /// The central manager reported a state.
    func bluetoothChanged(to state: CBManagerState) {
        bluetoothState = state
        let generation = connectionGeneration
        onPowerChange?(state)
        guard generation == connectionGeneration else { return }
        followBluetooth()
    }

    /// Brings the connection in line with ``bluetoothState`` (`PowerPlan`).
    func followBluetooth() {
        let action = PowerPlan.action(state: bluetoothState, linkUp: linkUpAt != nil,
                                      wantsLink: wantsLink, connectPending: connectIssuedAt != nil)
        switch action {
        case .nothing:
            break
        case .connect where !mayGoOnConnecting, .holdAttempt where !mayGoOnConnecting:
            // The app switched autoReconnect off since the drop.
            holdAttempt()
            wantsLink = false
            setPhase(.disconnected)
        case .connect:
            cancelCooldown()
            let generation = connectionGeneration
            setPhase(.connecting)
            guard generation == connectionGeneration else { return }
            radio.radioFind()
        case .holdAttempt:
            holdAttempt()
            setPhase(PowerPlan.waitingPhase(bluetoothState))
        case .dropLink:
            endLink()
            forgetPeripherals()
            lateDropPossible = true
            guard reportDrop(CBError(.notConnected)),
                  log("Bluetooth went away under the link") else { return }
            guard autoReconnect else {
                wantsLink = false
                setPhase(.disconnected)
                return
            }
            wantsLink = true
            isRepair = true
            setPhase(PowerPlan.waitingPhase(bluetoothState))
        }
    }

    /// Forgets a pending attempt or a running cooldown.
    private func holdAttempt() {
        renewalUnproven = false // Bluetooth takes the old link with it
        if connectIssuedAt != nil { lateDropPossible = true }
        cancelCooldown()
        clearConnectWatchdog()
        clearLinkReceiveState()
        forgetPeripherals()
    }

    /// Lets go of the peripheral objects, so that nothing they still report
    /// arrives here. CoreBluetooth can also invalidate them when Bluetooth goes
    /// away; ``radioFind()`` asks for a fresh one.
    func forgetPeripherals() {
        peripheral?.delegate = nil
        wantedPeripheral?.delegate = nil
        peripheral = nil
        wantedPeripheral = nil
    }

    // MARK: The stuck-connect watchdog

    /// Marks a connect attempt issued and starts the stuck-connect watchdog.
    /// It cancels the pending attempt and re-issues a fresh pending connect at
    /// once (see ``connectWatchdogFired()``). A pending connect has no timeout
    /// on iOS (that is what an overnight background link needs), but an
    /// attempt stuck in a broken handshake held a field phone link dead for
    /// 2 h 20 min (measured 21 Dec 2026) while the strap banked five hours of
    /// records. Note this clears `watchdogCancelInFlight`: a re-issue sets the
    /// flag only after this call returns.
    func markConnectIssued() {
        connectIssuedAt = .now
        watchdogCancelInFlight = false
        armConnectWatchdog()
    }

    /// (Re)starts the watchdog's timer for what is left of
    /// ``connectStallTimeout``. Does nothing without a pending attempt.
    func armConnectWatchdog() {
        connectWatchdog?.invalidate()
        connectWatchdog = nil
        guard let connectIssuedAt else { return }
        let wait: TimeInterval
        switch ReconnectPolicy.stallCheck(pendingFor: Self.seconds(since: connectIssuedAt),
                                          timeout: connectStallTimeout) {
        case .never: return
        case .again(let rest): wait = rest
        case .stalled: wait = 0
        }
        startConnectWatchdog(in: wait)
    }

    private func startConnectWatchdog(in wait: TimeInterval) {
        let wait = min(wait, 1e9) // an infinite timeout has no due time
        connectWatchdogDue = .now + .seconds(wait)
        connectWatchdog = Timer.scheduledTimer(withTimeInterval: wait, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.connectWatchdogFired() }
        }
    }

    /// A timer this many seconds late means the process was suspended.
    private static let watchdogLateness: TimeInterval = 10
    /// The seconds a waiting answer then gets to arrive.
    private static let watchdogGrace: TimeInterval = 5

    /// Ends the watchdog: the attempt answered, failed, dropped or was
    /// cancelled by the caller. Safe to call at any time.
    func clearConnectWatchdog() {
        connectIssuedAt = nil
        connectWatchdog?.invalidate()
        connectWatchdog = nil
        watchdogCancelInFlight = false
    }

    /// The watchdog's timer fired. When the attempt really has been pending
    /// for ``connectStallTimeout``, cancel it and, in the same turn, issue a
    /// fresh pending connect, never a cooldown wait, which would leave nothing
    /// pending for iOS to wake the app on. Otherwise wait for the remainder.
    func connectWatchdogFired() {
        connectWatchdog = nil
        guard let issuedAt = connectIssuedAt else { return }
        if Self.seconds(since: connectWatchdogDue) > Self.watchdogLateness {
            // Far too late: the app was suspended, and the answer to this
            // attempt may be waiting to be delivered. Give it a moment.
            startConnectWatchdog(in: Self.watchdogGrace)
            return
        }
        let pending = Self.seconds(since: issuedAt)
        guard ReconnectPolicy.stallCheck(pendingFor: pending, timeout: connectStallTimeout) == .stalled else {
            armConnectWatchdog()
            return
        }
        connectIssuedAt = nil
        guard log("connect pending \(Int(pending))s with no answer; cancelling the attempt and re-issuing it at once") else { return }
        guard radio.radioHasTarget else {
            scheduleReconnect()
            return
        }
        watchdogCancelInFlight = true
        radio.radioCancel()
        let generation = connectionGeneration
        reissueConnectAfterWatchdogCancel()
        // One use: set here and never by the re-issue itself, so only the first
        // answer after a cancel skips the cooldown. Set by the re-issue, every
        // genuine failure after it would reconnect at once, without end.
        guard generation == connectionGeneration else { return }
        watchdogCancelInFlight = phase == .connecting
    }

    /// Re-issues the connect after a watchdog cancel. Leaves the cancel flag
    /// cleared (``markConnectIssued()`` clears it); ``connectWatchdogFired()``
    /// sets it after this returns. Real drops and genuine failed connects do
    /// not come here: those go through ``scheduleReconnect(linkLifetime:)``.
    private func reissueConnectAfterWatchdogCancel() {
        guard radio.radioHasTarget else {
            wantsLink = false
            setPhase(.failed("link dropped with no peripheral to reconnect"))
            return
        }
        // Also without autoReconnect when the attempt is the app's own.
        guard mayGoOnConnecting, !manuallyDisconnected, !reconnectScheduled else {
            if connectIssuedAt != nil {
                // Issued since the cancel, and not wanted any more.
                clearConnectWatchdog()
                radio.radioCancel()
            }
            lateDropPossible = true // the answer to the cancel, still to come
            wantsLink = false
            setPhase(.disconnected)
            return
        }
        issueConnect()
    }

    /// Seconds since an instant, on a clock that keeps counting while the
    /// device sleeps and does not follow changes of the wall clock.
    static func seconds(since start: ContinuousClock.Instant) -> TimeInterval {
        (ContinuousClock.now - start) / .seconds(1)
    }

    // MARK: Command writes

    /// Queues one command payload, and writes it when it is its turn.
    func writeCommand(_ payload: Data, first: Bool = false) {
        if let now = commandWrites.add(payload, first: first) { writeNow(now) }
    }

    /// Writes one payload, and gives its answer a deadline when it asks for one.
    private func writeNow(_ payload: Data) {
        let asks = commandWrites.asksForAnswers
        radio.radioWrite(payload, withResponse: asks)
        guard asks else { return }
        writeTimer = Timer.scheduledTimer(withTimeInterval: CommandWriteQueue.answerDeadline, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.writeDeadlinePassed() }
        }
    }

    /// The strap answered the command write that was under way, or, late, the
    /// one that was given up.
    func commandWriteAnswered(_ error: Error?) {
        writeTimer?.invalidate()
        writeTimer = nil
        let answer = commandWrites.answered(refused: error != nil)
        if let retry = answer.retry {
            if handshake.answered, Self.isHello(retry) {
                handshake.repeatRefused() // answered meanwhile: no second try
            } else {
                radio.radioWrite(retry, withResponse: false)
            }
        }
        if let next = answer.next { writeNow(next) }
        // The app is told last: what it sends from there comes after these.
        let channel = Self.channelLabel(Channel.commandToStrap)
        guard let error else {
            onLog?("write acked on \(channel)")
            return
        }
        guard log("write REFUSED on \(channel): \(error.localizedDescription)") else { return }
        onWriteRefusal?(error)
    }

    /// The answer to the write under way did not come in time: the commands
    /// behind it go out without waiting for one (`CommandWriteQueue`).
    func writeDeadlinePassed() {
        writeTimer = nil
        for payload in commandWrites.deadlinePassed() { radio.radioWrite(payload, withResponse: false) }
        onLog?("no answer to a command write, going on without waiting for answers")
    }

    // MARK: The hello

    /// Sends the hello, once per link; the retries are the timer's.
    func sendHelloIfReady() {
        guard !helloSent, radio.radioCanWrite else { return }
        helloSent = true
        askHello()
        startHelloTimer()
    }

    /// Queues a hello ahead of every waiting command, unless one is still on
    /// its way to the strap.
    private func askHello() {
        let hello = Data(handshake.revision == 1 ? Self.clientHelloRevision1 : Self.clientHello)
        guard radio.radioCanWrite, !commandWrites.contains(hello) else { return }
        handshake.helloSent()
        writeCommand(hello, first: true)
    }

    private static func isHello(_ payload: Data) -> Bool {
        payload == Data(clientHello) || payload == Data(clientHelloRevision1)
    }

    /// The strap refused a hello: asks for revision 1 when it was revision 3
    /// (`HelloHandshake.helloRefused()`). During a history sync it only changes
    /// what the timer asks for afterwards, because a hello in the middle of a
    /// sync stops its data.
    func helloRefused() {
        guard handshake.helloRefused() else { return }
        if commandWrites.withdraw(Data(Self.clientHello)) { handshake.helloWithdrawn() }
        if historySession?.finished ?? true { askHello() }
        onLog?("the strap refused the revision-3 hello, asking for revision 1")
    }

    /// A successful hello reply arrived. A hello that still waits for its turn
    /// has no use any more: it would only come in between later commands.
    ///
    /// - Returns: whether to report the reply (`HelloHandshake`).
    func helloAnswered() -> Bool {
        for hello in [Self.clientHello, Self.clientHelloRevision1] where commandWrites.withdraw(Data(hello)) {
            handshake.helloWithdrawn()
        }
        return handshake.answerArrived()
    }

    private func startHelloTimer() {
        helloTimer?.invalidate()
        helloTimerStartedAt = .now
        helloTimer = Timer.scheduledTimer(withTimeInterval: helloAnswerTimeout, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.helloTimerFired() }
        }
    }

    /// No answer to the hello yet (`HelloHandshake`).
    func helloTimerFired() {
        helloTimer = nil
        let step = handshake.waitRanOut(waited: Self.seconds(since: helloTimerStartedAt),
                                        timeout: helloAnswerTimeout,
                                        historyRunning: historySession.map { !$0.finished } ?? false)
        switch step {
        case .finished:
            break
        case .waitAgain:
            startHelloTimer()
        case .askAgain:
            startHelloTimer()
            askHello()
            onLog?("no answer to the hello, asking again")
        case .resubscribeAndAsk:
            startHelloTimer()
            radio.radioResubscribe()
            askHello()
            onLog?("subscribing again in case the strap is paired by now")
        case .giveUp(let reportSilence):
            guard log("no answer to the hello, giving up on this link") else { return }
            if reportSilence, linkUpAt != nil { onLinkProblem?(.strapError(.silentStrap)) }
        }
    }

    // MARK: Subscriptions and discovery

    /// A subscription took or failed.
    func subscriptionAnswered(_ channel: CBUUID, isNotifying: Bool, error: Error?) {
        let name = Self.channelLabel(channel)
        let isStrapChannel = Channel.strapNotifies.contains(channel)
        guard let error else {
            if isNotifying {
                if isStrapChannel { handshake.subscriptionAccepted() }
                onLog?("notify active on \(name)")
            }
            return
        }
        let refusal = SubscriptionRefusal(error)
        let report = isStrapChannel && refusal != .notFromStrap && handshake.subscriptionRefused(refusal)
        let generation = connectionGeneration
        onLog?("notify state for \(name) failed: \(error.localizedDescription)")
        guard report, generation == connectionGeneration else { return }
        onLinkProblem?(refusal == .pairingNeeded
            ? .pairingNeeded
            : .subscriptionRefused("\(name): \(error.localizedDescription)"))
    }

    /// The strap's own service cannot be used on this link. The link stays:
    /// the standard services may still work.
    func strapServiceUnusable(_ reason: String) {
        handshake.stop()
        let generation = connectionGeneration
        onLog?(reason)
        guard generation == connectionGeneration else { return }
        onLinkProblem?(.serviceUnavailable(reason))
    }
}
