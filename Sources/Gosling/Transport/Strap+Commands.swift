import Foundation

/// The command senders: everything an app tells the strap to DO.
///
/// Split out of `Strap.swift` so the connection type stays readable; these
/// are all methods of ``Strap`` and read its transport state directly.
extension Strap {
    /// Sends console command lines to the strap, batched 8 per write
    /// (``LinkEtiquette/maxBatchPerWrite``). The harness's own tooling talks
    /// through this; app builders generally do not need it. Lines carry no
    /// trailing newline: the batching adds it.
    ///
    /// The write is acknowledged first; if the strap refuses that write
    /// type (it does, sometimes, even on a healthy link: the console's
    /// memory read only ever landed fire-and-forget), `didWriteValueFor`
    /// retries the same payload without the write response.
    ///
    /// - Throws: ``StrapError/notConnected`` when nothing is connected,
    ///   ``StrapError/silentStrap`` when connected but the console channel
    ///   never turned up.
    /// The harness's console plumbing (tests and tools only): writes raw
    /// console lines the strap echoes. Internal so no app can reach the
    /// console channel by accident; the curated methods above are the whole
    /// public surface.
    func sendConsole(_ lines: [String]) throws {
        guard let consoleInChar else { throw StrapError.silentStrap }
        guard let peripheral else { throw StrapError.notConnected }
        for payload in Console.batchedWrites(from: lines) {
            pendingConsoleWrites.append(payload)
            peripheral.writeValue(payload, for: consoleInChar, type: .withResponse)
        }
    }

    /// Arms the live heart-rate stream (TOGGLE_REALTIME_HR, command 3, payload 0x01).
    ///
    /// 5/MG only: the strap emits live samples only while armed, so arm it
    /// while something needs live heart rate (and disarm with
    /// ``disarmRealtimeHR()`` when nothing does). Call this once after a hello lands or the link sits up
    /// with live BPM stuck at "–" forever. Fire-and-forget like every other command write:
    /// `didWriteValueFor` retries it if the strap refuses the acknowledged form.
    ///
    /// - Returns: the sequence number assigned to the write, nil when not connected.
    @discardableResult
    public func armRealtimeHR() -> UInt8? {
        send(command: 3, params: [0x01])
    }

    /// Disarms the live heart-rate stream (TOGGLE_REALTIME_HR, command 3,
    /// payload 0x00): the reverse of ``armRealtimeHR()``. The strap stops
    /// emitting live samples, which saves strap battery when no screen needs
    /// the live BPM. Fire-and-forget like every other command write:
    /// `didWriteValueFor` retries it if the strap refuses the acknowledged
    /// form.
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
    /// change settings that outlive the stream: the wrist selection (123)
    /// and the raw-save toggle (125). The bisection showed the stream does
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
        var seq: UInt8?
        for (i, write) in chosen.enumerated() {
            let s = send(command: write.command, params: write.params)
            if i == 0 { seq = s }
        }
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
    /// - **Reply result bytes.** Live test saw result 1 for "on" and
    ///   2 for "off", although 2 means "not yet" in other replies, so do
    ///   not wait for a 1 after switching off (the console also logs "Live Steps Data On" /
    ///   "Live Steps Data Off"). Any other payload value, or an empty
    ///   payload, fails.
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

    /// Starts a historical offload session: the strap's stored-memory drain.
    ///
    /// The session runs the whole conversation itself (abort leftover, query
    /// range, trigger, ack every burst, finish on COMPLETE) and reports on
    /// ``HistorySync/onEvent``. Starting a second session while one is open
    /// replaces it: the first is retired (its `retire()`, reported as
    /// ``HistorySync/Event/superseded``), sends nothing more, and leaves
    /// its un-acked records on the strap for this one.
    ///
    /// A burst carrying frames that fail to parse has its ack refused
    /// (``HistorySync/Event/burstDamaged``): its records stay on the strap
    /// and come again in the next session. A burst that stays damaged is
    /// acked the second time, so the sync cannot block for ever.
    ///
    /// ```swift
    /// let session = strap.syncHistory()
    /// session.onEvent = { event in ... }
    /// ```
    @discardableResult
    public func syncHistory() -> HistorySync {
        historySession?.retire()
        let session = HistorySync { [weak self] command, params in
            // An ack for the burst position a previous session refused as
            // damaged clears the memory: that position is acked now (also
            // via acknowledgeBurst() under holdAcks), undamaged or damaged
            // but handed over, and the strap can free it.
            if command == 0x17, params == self?.refusedBurstAckParams {
                self?.refusedBurstAckParams = nil
            }
            self?.send(command: command, params: params)
        }
        // The refused burst's params ride into this session: the same burst
        // damaged again is treated normally instead of blocked for ever.
        session.refusedAckParams = refusedBurstAckParams
        session.onBurstRefused = { [weak self] params in
            self?.refusedBurstAckParams = params
        }
        historySession = session
        session.start()
        return session
    }

    /// Sets the strap's real-time clock to `date` (SET_CLOCK, cmd 0x0A) and
    /// reads it back (GET_CLOCK, cmd 0x0B).
    ///
    /// Do this before asking for history on a strap you have never clocked:
    /// an un-clocked 5.0 refuses to bank sensor data at all. Every connect
    /// does it automatically unless ``autoClockOnHello`` is false. The
    /// 8-byte payload is the hardware-validated 5/MG form.
    public func setClock(to date: Date = Date()) {
        let now = UInt32(max(0, date.timeIntervalSince1970))
        send(command: 0x0A, params: [
            UInt8(now & 0xFF), UInt8((now >> 8) & 0xFF),
            UInt8((now >> 16) & 0xFF), UInt8((now >> 24) & 0xFF),
            0, 0, 0, 0,
        ])
        send(command: 0x0B)
    }
}