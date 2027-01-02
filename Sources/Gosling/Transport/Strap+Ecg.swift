import Foundation

/// The ECG commands: the curated writes an app needs to tell the strap
/// which wrist it is on and to run an ECG reading.
///
/// Split out of `Strap+Commands.swift` like the rest of the command
/// senders; these are all methods of ``Strap``. The ECG writes carry a
/// two-byte `[revision, arg]` payload (revision 0x01), the same form the
/// raw stream's ECG gate already uses.
extension Strap {
    /// Which wrist the strap is worn on, for ECG purposes.
    public enum EcgWrist: UInt8, Sendable {
        /// Right wrist.
        case right = 1
        /// Left wrist.
        case left = 2
    }

    /// What to do with a running ECG session.
    public enum EcgControl: UInt8, Sendable {
        /// Stop the session (control byte 1).
        case stop = 1
        /// Start a session (control byte 2).
        case start = 2
        /// Restart the session (control byte 3).
        case restart = 3
    }

    /// Tells the strap which wrist it is worn on (command 123).
    ///
    /// The one ECG write known to persist on the strap. Reversible by sending
    /// the other wrist.
    ///
    /// - Returns: the sequence number assigned to the write, nil when not
    ///   connected.
    @discardableResult
    public func selectEcgWrist(_ wrist: EcgWrist) -> UInt8? {
        send(command: 123, params: [0x01, wrist.rawValue])
    }

    /// Turns the strap's filtered-ECG output on or off (command 139,
    /// the same gate the raw stream uses).
    ///
    /// - Returns: the sequence number assigned to the write, nil when not
    ///   connected.
    @discardableResult
    public func setEcgFiltered(on: Bool) -> UInt8? {
        send(command: 139, params: [0x01, on ? 0x01 : 0x00])
    }

    /// Turns the strap's raw-ECG saving on or off (command 125).
    ///
    /// While it is on and an ECG session runs, the strap stores three large
    /// records a second for the next history sync: raw ECG
    /// (``RawEcgRecord``), raw optical (revision 20) and raw motion (revision
    /// 21), about 5 kB together. Measured 2026-12-29: 225 of each, in the
    /// same seconds, starting and stopping with the readings. Leave it off if
    /// the live filtered trace is enough.
    ///
    /// Whether the switch itself stays on after the session or the link was
    /// never measured. ``ecgStopPlan()`` switches it off, so finish a reading
    /// with that.
    ///
    /// - Returns: the sequence number assigned to the write, nil when not
    ///   connected.
    @discardableResult
    public func setEcgRawSave(on: Bool) -> UInt8? {
        send(command: 125, params: [0x01, on ? 0x01 : 0x00])
    }

    /// Starts, stops or restarts the ECG session (command 124).
    ///
    /// - Returns: the sequence number assigned to the write, nil when not
    ///   connected.
    @discardableResult
    public func controlEcg(_ control: EcgControl) -> UInt8? {
        let seq = send(command: 124, params: [0x01, control.rawValue])
        if seq != nil { ecgRunning = control != .stop }
        return seq
    }

    /// Stops a historical offload that is in flight (command 20).
    ///
    /// Non-destructive: the strap frees its stored records only when the
    /// history session acks the end, so an aborted drain re-offloads
    /// intact. Part of the ECG start list because a running offload
    /// competes with the ECG trace for the strap's attention. An open
    /// ``HistorySync`` ends with ``HistorySync/Event/superseded``; to stop
    /// just that session, ``HistorySync/abort()`` does the same.
    ///
    /// - Returns: the sequence number assigned to the write, nil when not
    ///   connected.
    @discardableResult
    public func abortHistoricalTransmits() -> UInt8? {
        historySession?.prepareToGiveWay()
        let seq = send(command: 20, params: [0x00])
        historySession?.giveWay()
        return seq
    }

    /// The writes that set up an ECG reading, in order: wrist selection,
    /// filtered output on, raw save on, offload abort, ECG generation
    /// start.
    ///
    /// Pure and testable: the app sends these one at a time and waits for
    /// each reply (matched by sequence) before sending the next; Gosling
    /// does not sequence them itself.
    public nonisolated static func ecgStartPlan(wrist: EcgWrist) -> [(command: UInt8, params: [UInt8])] {
        [
            (123, [0x01, wrist.rawValue]),      // SELECT_ECG_WRIST
            (139, [0x01, 0x01]),                 // filtered-ECG gate on
            (125, [0x01, 0x01]),                 // raw save on
            (20, [0x00]),                        // ABORT_HISTORICAL_TRANSMITS: offload out of the way
            (124, [0x01, 0x02]),                 // ECG generation START
        ]
    }

    /// The writes that restart an ECG reading: offload abort, then ECG
    /// generation restart. Same sequencing rule as ``ecgStartPlan(wrist:)``.
    public nonisolated static func ecgRestartPlan() -> [(command: UInt8, params: [UInt8])] {
        [
            (20, [0x00]),                        // ABORT_HISTORICAL_TRANSMITS
            (124, [0x01, 0x03]),                 // ECG generation RESTART
        ]
    }

    /// The writes that end an ECG reading: generation stop, raw save off,
    /// filtered gate off. Same sequencing rule as ``ecgStartPlan(wrist:)``.
    /// The wrist selection stays as it was set.
    public nonisolated static func ecgStopPlan() -> [(command: UInt8, params: [UInt8])] {
        [
            (124, [0x01, 0x01]),                 // ECG generation STOP
            (125, [0x01, 0x00]),                 // raw save off
            (139, [0x01, 0x00]),                 // filtered gate off
        ]
    }
}