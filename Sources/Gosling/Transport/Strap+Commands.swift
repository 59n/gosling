import Foundation

/// The command senders: everything an app tells the strap to DO.
///
/// Split out of `Strap.swift` so the connection type stays readable; these
/// are all methods of ``Strap`` and read its transport state directly.
extension Strap {
    /// Arms the strap's second live heart-rate stream (TOGGLE_REALTIME_HR,
    /// command 3, payload 0x01).
    ///
    /// You do not need it to show a live heart rate: ``onHeartRate`` delivers
    /// that with nothing armed. This makes the strap also push type-0x28
    /// frames, which arrive on ``onFrame`` as ``Frame/realtimeSample``, and it
    /// costs strap battery for as long as it is on. Switch it off with
    /// ``disarmRealtimeHR()``.
    ///
    /// - Returns: the sequence number assigned to the write, nil when not connected.
    @discardableResult
    public func armRealtimeHR() -> UInt8? {
        send(command: 3, params: [0x01])
    }

    /// Disarms the live heart-rate stream (TOGGLE_REALTIME_HR, command 3,
    /// payload 0x00): the reverse of ``armRealtimeHR()``. The type-0x28 frames
    /// stop, which saves strap battery; ``onHeartRate`` keeps delivering.
    ///
    /// - Returns: the sequence number assigned to the write, nil when not connected.
    @discardableResult
    public func disarmRealtimeHR() -> UInt8? {
        send(command: 3, params: [0x00])
    }

    /// The canonical arm sequence: opcode -> payload, in the order the
    /// hardware verified. 81 must go first, then the IMU selector, then the
    /// ECG filter gate, the offload abort, and ECG generation START last.
    ///
    /// Every write here is undone by ``stopRawStream()`` or ends on its own
    /// (the offload abort leaves un-acked records on the strap). Two writes
    /// from the original experiment are deliberately left out because they
    /// change settings the stream does not own: the wrist selection (123),
    /// which persists on the strap, and the raw-save toggle (125), where
    /// nobody measured whether it does. The bisection showed the stream does
    /// not need either (81+106+139+124 streamed on its own).
    public nonisolated static let armSequence: [(command: UInt8, params: [UInt8])] = [
        (81, [0x01]),                    // START_RAW_DATA: must go first
        (106, [0x01, 0x01]),             // IMU selector on
        (139, [0x01, 0x01]),             // ECG filtered toggle on: the stream gate
        (20, [0x00]),                    // ABORT_HISTORICAL_TRANSMITS: offload out of the way
        (124, [0x01, 0x02]),             // ECG data generation START
    ]

    /// The writes ``armRawStream(members:)`` would send: the full sequence,
    /// or (when `members` is non-nil) only the listed command numbers, in
    /// canonical order. Pure, so the bisection experiment is testable
    /// without a connected strap.
    public nonisolated static func armWrites(members: [UInt8]?) -> [(command: UInt8, params: [UInt8])] {
        guard let members else { return armSequence }
        return armSequence.filter { members.contains($0.command) }
    }

    /// Arms the high-rate raw stream. While armed, the strap floods type-0x2B
    /// ``Frame/realtimeRawSample`` records; parse them off ``onFrame``.
    ///
    /// Five writes, and the ORDER matters. Hardware-verified on
    /// 5/MG: opcode 106 alone acknowledges but never starts the
    /// producer, so START_RAW_DATA (81) must go first, then the two-byte IMU
    /// selector (106). The full-sequence bisection on the test strap
    /// (2026-12-14, ten runs via the `members` knob) then proved which
    /// write is load-bearing: 106, the IMU selector. Every run carrying 106
    /// flooded (52 raw frames at tally, 127 at 90 s on the full arm); every
    /// run without it was silent, including the ECG gate trio
    /// 81+139+124: the gate alone does not open the producer.
    /// One caveat: the flood is also strap-state dependent (the first three
    /// full-arm runs after a 40-minute idle gap stayed silent despite 106).
    /// The ECG writes carry a two-byte `[revision, arg]` payload
    /// (revision 0x01). Fire-and-forget like
    /// every other command write.
    ///
    /// One of the writes (20) stops a history download, so an open
    /// ``HistorySync`` ends with ``HistorySync/Event/superseded``.
    ///
    /// - Parameters:
    ///   - members: the bisection knob. When non-nil, ONLY the listed command
    ///     numbers are sent, in canonical order (see ``armSequence``). nil
    ///     (the default) sends all five.
    /// - Returns: the sequence number assigned to the first write, nil when
    ///   nothing is connected or no member matched.
    @discardableResult
    public func armRawStream(members: [UInt8]? = nil) -> UInt8? {
        let chosen = Self.armWrites(members: members)
        guard !chosen.isEmpty else { return nil }
        let stopsHistory = chosen.contains { $0.command == 20 }
        if stopsHistory { historySession?.prepareToGiveWay() }
        var seq: UInt8?
        for (i, write) in chosen.enumerated() {
            let s = send(command: write.command, params: write.params)
            if i == 0 { seq = s }
        }
        // After the writes: a session started from the old one's last event
        // must not be stopped by them.
        if stopsHistory { historySession?.giveWay() }
        return seq
    }

    /// Halts the raw stream armed by ``armRawStream(members:)``: STOP_RAW_DATA, the
    /// IMU selector back off, the ECG gate closed, generation stopped. It also
    /// switches the raw-save toggle off, which earlier versions of the arm
    /// sequence left on, so a strap armed by an older build returns to its
    /// default. Safe when nothing is armed.
    public func stopRawStream() {
        send(command: 82, params: [0x01])
        send(command: 106, params: [0x01, 0x00])
        send(command: 139, params: [0x01, 0x00])
        send(command: 125, params: [0x01, 0x00]) // raw-save off
        send(command: 124, params: [0x01, 0x01]) // ControlSignal.stop = 1
    }

    /// Toggles the live step stream (TOGGLE_REALTIME_STEPS, command 0xA0).
    ///
    /// New in fw 50.44 (absent from 50.41). While armed, the strap pushes a
    /// 36-byte type-0x29 ``LiveStepsSample`` on the sensor-data characteristic
    /// **every second** (verified: 90 packets in 90 s, counter 0..89, on the
    /// test strap 2026-12-15). The step count is a running total sent on a
    /// fixed 1 Hz cadence, not an event-driven "a step happened" notify:
    /// read the latest value.
    ///
    /// Two behaviours worth knowing:
    /// - **Auto-off.** Other reports say the stream stops by itself after
    ///   about 12 hours. Not yet measured here; switch it on again every
    ///   few hours if you need it all day.
    /// - **Reply.** Both "on" and "off" are answered with result 1
    ///   (success), checked on the 2026-12-15 capture. Any other payload
    ///   value, or an empty payload, fails.
    ///
    /// ```swift
    /// strap.toggleLiveSteps(on: true)   // stream starts within a second
    /// strap.toggleLiveSteps(on: false)  // stream stops within a second
    /// ```
    ///
    /// Fire-and-forget like every other command write.
    ///
    /// - Returns: the sequence number assigned to the write, nil when not
    ///   connected.
    @discardableResult
    public func toggleLiveSteps(on: Bool) -> UInt8? {
        send(command: 0xA0, params: [on ? 0x01 : 0x00])
    }

    /// Starts downloading the history stored on the strap.
    ///
    /// The returned session does the whole conversation with the strap and
    /// reports on ``HistorySync/onEvent``. Set that right away, in the same
    /// function:
    ///
    /// ```swift
    /// let session = strap.syncHistory()
    /// session.onEvent = { event in print(event) }
    /// ```
    ///
    /// ``HistorySync`` explains the events, saving before acking, and
    /// downloading in sittings.
    ///
    /// Only one session runs at a time. One that is still open ends with
    /// ``HistorySync/Event/superseded``, and its un-acked records come again
    /// in the new one. If its `onEvent` starts a session itself at that
    /// moment, that session is the one returned here.
    ///
    /// Without a connected strap the session ends with
    /// ``HistorySync/Event/linkDropped`` as soon as the calling code returns
    /// to the run loop.
    @discardableResult
    public func syncHistory() -> HistorySync {
        historySession?.prepareToGiveWay()
        historySession?.giveWay()
        // Giving way cleared historySession. If it is set, the old session's
        // onEvent called this method.
        if let open = historySession { return open }

        let session = HistorySync { [weak self] command, params in
            // The refused burst is acked now, so there is nothing to
            // remember any more. Unless the records stay: then it comes again.
            if command == 0x17, self?.historySession?.keepsRecords != true {
                self?.refusedBursts.remove(params)
            }
            self?.send(command: command, params: params)
        }
        session.toleratedBursts = refusedBursts
        session.inheritedBookmark = owedBookmark
        session.onRefusal = { [weak self] params in
            self?.refusedBursts.insert(params)
        }
        session.onQuiet = { [weak self, weak session] in
            self?.flushFragmentBuffers(to: session)
        }
        session.onFinished = { [weak self, weak session] in
            guard let self, self.historySession === session else { return }
            self.historySession = nil
            // An ordinary session settles it only with an ack, which frees
            // records. Without a reply a session knows nothing new about it.
            if let session, session.keepsRecords ? session.range != nil : session.hasAcked {
                self.owedBookmark = session.owedBookmark
            }
            self.sendHeldClock()
        }
        historySession = session
        session.start()
        if !radio.radioCanWrite {
            // Nothing was sent. Told a moment later, so that the caller has
            // set onEvent by then.
            Task { @MainActor in session.endForLostLink() }
        }
        return session
    }

    /// Sends the clock that waited for a history session to end. Runs before the
    /// session's last event, so a sync started in there comes after it.
    func sendHeldClock() {
        guard clockHeld else { return }
        clockHeld = false
        setClock()
    }

    /// Sets the strap's real-time clock to `date` (SET_CLOCK, cmd 0x0A) and
    /// reads it back (GET_CLOCK, cmd 0x0B).
    ///
    /// Do this before asking for history on a strap you have never clocked:
    /// an un-clocked 5.0 refuses to bank sensor data at all. Every connect
    /// does it automatically unless ``autoClockOnHello`` is false. The
    /// 8-byte payload is the hardware-validated 5/MG form.
    ///
    /// Don't call it while a history sync runs: that stops the sync's data.
    ///
    /// The strap's clock runs from 1970 to early 2106. A `date` outside that
    /// range, infinite ones included, is set to the nearest end of it, and one
    /// that is not a number to 1970.
    public func setClock(to date: Date = Date()) {
        send(command: 0x0A, params: Self.clockParams(date))
        send(command: 0x0B)
    }

    /// The SET_CLOCK parameters: unix seconds as u32 LE, then 4 zeros.
    nonisolated static func clockParams(_ date: Date) -> [UInt8] {
        Frame.le32Bytes(UInt32(AlarmEncoder.epochMs(date) / 1000)) + [0, 0, 0, 0]
    }
}