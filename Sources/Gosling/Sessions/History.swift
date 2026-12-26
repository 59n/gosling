import Foundation

/// One historical-offload session: the strap's stored-memory drain, driven
/// end to end by the harness.
///
/// # What this is
///
/// The strap keeps days of sensor records in flash. An offload session hands
/// them to the app in bursts: the app triggers a dump, the strap streams
/// records (0x2F packets) and burst markers (0x31 events), and EACH burst
/// must be acknowledged (0x17) before the strap sends the next one. The ack,
/// not a re-trigger, is what walks the drain to completion. That whole
/// conversation used to live in app code; it lives here now.
///
/// # Usage
///
/// ```swift
/// let session = strap.syncHistory()
/// session.onEvent = { event in
///     switch event {
///     case .record(let packet): save(packet)
///     case .complete(let n):    log("drained \(n) records")
///     default:                  break
///     }
/// }
/// // Later, to stop early: session.abort()
/// ```
///
/// # Nothing is lost
///
/// The strap frees banked records only when the app acks a burst end, so a
/// session that stops early (``abort()``, a dropped link) leaves every
/// un-acked record on the strap for the next session. Stopping is safe at
/// any moment.
///
/// # Backfilling weeks of history
///
/// A full drain is big: the circular flash holds ~20 days (~86,400 records
/// a day, ~1M+ records total) and the strap pushes at ~50 records a second,
/// so an untouched full sync runs for hours. Apps that want weeks of
/// history in sittings have three levers, all measured:
///
/// - ``stopAfterRecords``: the session ends itself at N records. The stop
///   is an abort, so the un-acked remainder stays on the strap and the
///   NEXT ``Strap/syncHistory()`` resumes exactly where this one stopped.
///   That is the whole backfill pattern: sync a slice per sitting, repeat.
///   ```swift
///   let session = strap.syncHistory()
///   session.stopAfterRecords = 50_000      // one sitting's worth
///   session.onEvent = { ... }              // .complete fires at the cap
///   ```
/// - ``abort()``: the same stop, on demand (a screen went away, the user
///   pulled the strap off).
/// - The ACK loop is also the pacing knob: the strap sends the next burst
///   only after the app acks the last one (0x17). Delay the ack and the
///   drain waits. By default this session acks immediately because the
///   strap's own bursts are already small (~50 records); set
///   ``HistorySync/holdAcks`` to ack only once the app has saved a burst.
///
/// Finer slicing (jump to a specific timestamp instead of draining from
/// the trim position) exists on the wire too, as SET_READ_POINTER (0x21)
/// and FORCE_TRIM (0x19), but no capture has exercised them from an app
/// yet, so gosling does not wrap them. See UNKNOWNS.md.
@MainActor public final class HistorySync {
    /// What the session reports, in order, as the drain runs.
    public enum Event: Equatable, Sendable {
        /// The strap began a burst of records.
        case burstStart
        /// One stored record arrived, parsed (heart rate, SpO2, motion).
        case record(DataPacket)
        /// A data record (frame kind `.data`, 0x2F) that Gosling could not
        /// decode: an unknown record type or a failed parse. The raw frame is
        /// handed over so the app can store it; the burst ack frees it on the
        /// strap like any other record, so an app that ignores this event
        /// loses the record for good.
        case unparsedRecord(Frame)
        /// Bytes that failed to parse as a frame (a bad checksum or a
        /// length mismatch) arrived while a burst was open, between
        /// its START and END. The raw bytes are handed over as they arrive:
        /// the kind of a damaged frame cannot be trusted, so the app cannot
        /// tell which record they carried. Any damaged frame in a burst
        /// marks that burst damaged; see ``burstDamaged``.
        case damagedFrame([UInt8])
        /// A burst ended. Unless ``HistorySync/holdAcks`` is set, the
        /// session has already sent the strap's ack (the ack is what makes
        /// the strap send the next burst), so this is purely informational.
        /// With ``HistorySync/holdAcks`` set, the drain now waits for
        /// ``HistorySync/acknowledgeBurst()``.
        case burstEnd
        /// A burst ended with damaged frames inside it. No ack was sent and
        /// no ack is held: the session ended with the abort (0x14), so the
        /// un-acked records stay on the strap and the next
        /// ``Strap/syncHistory()`` receives the burst again. The damaged
        /// bytes were already handed over as ``damagedFrame(_:)``. The same
        /// burst damaged a second time is acked as normal instead, so a
        /// permanently bad record cannot block the sync for ever.
        case burstDamaged
        /// Every record is handed over. `records` counts the packets this
        /// session received.
        case complete(records: Int)
        /// The link dropped mid-session. Un-acked records stay on the strap;
        /// start a fresh ``Strap/syncHistory()`` after the reconnect.
        case linkDropped
        /// A newer ``Strap/syncHistory()`` replaced this session before it
        /// finished. It sends nothing more: a held ack is dropped, so a late
        /// ``HistorySync/acknowledgeBurst()`` returns false, and its un-acked
        /// records stay on the strap for the new session.
        case superseded
    }

    /// Called for every event, in order, on the main actor.
    public var onEvent: ((Event) -> Void)?

    /// How many records this session has received so far.
    public private(set) var recordCount = 0

    /// How many data records (0x2F) this session received but could not
    /// decode (an unknown record type or a failed parse). They arrive as
    /// ``Event/unparsedRecord(_:)`` with the raw frame; they do NOT count
    /// toward ``recordCount`` or ``stopAfterRecords``.
    public private(set) var unparsedRecordCount = 0

    /// When set, the session ends itself once it has handed over this many
    /// records: the last record still arrives, then the session aborts
    /// (0x14), exactly like ``abort()``. Non-destructive, so the next
    /// ``Strap/syncHistory()`` resumes at the stopped position. This is
    /// the backfill slicing primitive: one sitting's worth of history per
    /// session. `nil` (the default) drains everything on the strap.
    public var stopAfterRecords: Int?

    /// When true, the session does NOT ack a burst on its own. It reports
    /// ``Event/burstEnd`` and waits until the app calls
    /// ``acknowledgeBurst()``, so an app can ack only after it has stored the
    /// burst durably. The ack is what lets the strap free those records, so
    /// acking before a save that never finishes (the app suspended or killed
    /// in between) loses them; holding closes that window. The strap sends
    /// nothing more until the ack, so at most one burst is ever pending.
    /// Set it before the first burst ends. Default false: ack at once.
    ///
    /// With the default (false) the ack goes out the moment the burst ends,
    /// so an app must have stored every ``Event/record(_:)`` and
    /// ``Event/unparsedRecord(_:)`` by the time ``Event/burstEnd`` arrives
    /// (store synchronously in the callback), or set ``holdAcks`` and call
    /// ``acknowledgeBurst()`` after its save.
    public var holdAcks = false

    /// True while a burst has ended and its ack is held for
    /// ``acknowledgeBurst()``.
    public var hasPendingAck: Bool { pendingAck != nil }

    /// The held ack's params, while ``holdAcks`` keeps one back.
    private var pendingAck: [UInt8]?

    /// The ackParams of the last burst a previous session refused as damaged,
    /// set by ``Strap/syncHistory()``. An END carrying these params that is
    /// damaged again is treated normally (acked or held, ``Event/burstEnd``):
    /// its bytes were already handed over as ``Event/damagedFrame(_:)``, and
    /// refusing it again would block the sync for ever.
    var refusedAckParams: [UInt8]?

    /// Called when this session refuses a burst END as damaged, with the
    /// ackParams it refused, so ``Strap`` can remember them for the next
    /// session. Set by ``Strap/syncHistory()``.
    var onBurstRefused: (([UInt8]) -> Void)?

    /// True between a burst START and its END: a damaged frame inside this
    /// window marks the burst damaged (``noteDamagedFrame(_:)``).
    private var burstOpen = false

    /// True when a damaged frame arrived inside the open burst; the END
    /// refuses its ack instead of acking. Resets at each START.
    private var burstDamaged = false

    /// True once the session ended, by completion, abort or a dropped link.
    /// A finished session ignores further frames; start a new one with
    /// ``Strap/syncHistory()``.
    public private(set) var finished = false

    /// The strap's write path, captured at creation so the session can send
    /// its opcodes without holding the Strap (and tests can fake it).
    private let send: (_ command: UInt8, _ params: [UInt8]) -> Void

    init(send: @escaping (_ command: UInt8, _ params: [UInt8]) -> Void) {
        self.send = send
    }

    /// Fires the three-step ritual: abort any leftover dump, ask what data
    /// exists, then trigger the offload. Opcodes and payloads are the
    /// device-verified forms (the trigger's `[0x00]` payload is load-bearing:
    /// an empty body was verified on the test strap to serve zero records).
    func start() {
        send(0x14, [0x00]) // ABORT_HISTORICAL_TRANSMITS: clear any leftover dump
        send(0x22, [])     // GET_DATA_RANGE: what does the strap have banked?
        send(0x16, [0x00]) // SEND_HISTORICAL_DATA: start the drain
    }

    /// Stops the drain early. The strap keeps every un-acked record; the next
    /// session re-offloads from where this one stopped. Non-destructive: no
    /// trim moves, nothing is deleted.
    public func abort() {
        guard !finished else { return }
        finished = true
        pendingAck = nil
        send(0x14, [0x00])
    }

    /// Sends the ack held back for the last burst (``holdAcks``), which
    /// lets the strap free that burst and send the next one. Returns false
    /// and sends nothing when no ack is held, or when the session already
    /// ended: an ack after an abort or a dropped link would reach the strap
    /// out of sequence, and the un-acked burst simply comes again next
    /// session.
    @discardableResult
    public func acknowledgeBurst() -> Bool {
        guard !finished, let params = pendingAck else { return false }
        pendingAck = nil
        send(0x17, params)
        return true
    }

    /// Feeds one frame from the strap into the session. Called by ``Strap``
    /// on every arriving frame while a session is open.
    func ingest(_ frame: Frame) {
        guard !finished else { return }
        if let packet = frame.dataPacket {
            recordCount += 1
            onEvent?(.record(packet))
            // The backfill cap: the record above was the last one this
            // session hands over. Abort now (non-destructive: the strap
            // keeps every un-acked record for the next session).
            if let cap = stopAfterRecords, recordCount >= cap {
                finished = true
                pendingAck = nil
                send(0x14, [0x00])
                onEvent?(.complete(records: recordCount))
            }
            return
        }
        if frame.kind == .data {
            // A data record Gosling could not decode (unknown record type or
            // failed parse). Hand the raw frame over instead of dropping it:
            // the burst ack below frees this record on the strap like any
            // other, so a silent drop here would lose it for good. Not
            // counted toward recordCount or stopAfterRecords.
            unparsedRecordCount += 1
            onEvent?(.unparsedRecord(frame))
            return
        }
        guard let event = frame.historyEvent else { return }
        switch event.meta {
        case .start:
            burstOpen = true
            burstDamaged = false   // the damaged flag resets at each START
            onEvent?(.burstStart)
        case .end:
            burstOpen = false
            // The ack is the strap's next-burst trigger. It copies the END
            // event's sector:offset bytes RAW, uninterpreted.
            // With holdAcks the ack waits for acknowledgeBurst().
            if burstDamaged, let params = event.ackParams, params != refusedAckParams {
                // The burst carried frames Gosling could not parse: no ack
                // and no held ack, the session ends with the abort, and
                // burstDamaged replaces burstEnd. The un-acked records stay
                // on the strap, so the next session receives the burst again.
                // The params go to Strap: the same burst damaged again is
                // treated normally, its bytes already handed over, so a
                // permanently bad record cannot block the sync for ever.
                finished = true
                pendingAck = nil
                onBurstRefused?(params)
                send(0x14, [0x00])
                onEvent?(.burstDamaged)
                return
            }
            if let params = event.ackParams {
                if holdAcks { pendingAck = params } else { send(0x17, params) }
            }
            onEvent?(.burstEnd)
        case .complete:
            finished = true
            onEvent?(.complete(records: recordCount))
        }
    }

    /// Called by ``Strap`` when bytes arriving on a frame channel failed to
    /// parse as a frame while a session is open. The kind of a damaged frame
    /// cannot be trusted, so this cannot tell what record they carried: the
    /// raw bytes are handed over as ``Event/damagedFrame(_:)``, and while a
    /// burst is open they mark that burst damaged. Damaged frames outside a
    /// burst are ignored.
    func noteDamagedFrame(_ bytes: [UInt8]) {
        guard !finished, burstOpen else { return }
        onEvent?(.damagedFrame(bytes))
        burstDamaged = true
    }

    /// Called by ``Strap`` when the link drops under a live session.
    func noteLinkDropped() {
        guard !finished else { return }
        finished = true
        pendingAck = nil
        onEvent?(.linkDropped)
    }

    /// Retires this session because a newer ``Strap/syncHistory()`` replaced
    /// it. It sends no command (the new session's ``start()`` already sends
    /// the abort 0x14 first), drops any held ack, reports
    /// ``Event/superseded`` and stops: a late ``acknowledgeBurst()`` returns
    /// false, and the un-acked records stay on the strap for the new session.
    /// No-op on a session that already finished.
    func retire() {
        guard !finished else { return }
        finished = true
        pendingAck = nil
        onEvent?(.superseded)
    }
}

/// A historical-sync bookkeeping event (frame type 0x31).
///
/// # What these are
///
/// The strap's side of the historical-data conversation. The app asks for a
/// range (0x22), triggers a dump (0x16, once), and the strap answers in
/// bursts: ~50 data packets (0x2F), then a 0x31 HISTORY_END carrying the
/// sector:offset the app must acknowledge (0x17), then the next burst
/// automatically, and finally a HISTORY_COMPLETE. The ACK, not a re-send of
/// 0x16, is what makes the strap continue (confirmed by every drain in
/// our captures).
///
/// # Shape ("inner" = frame payload starting at frame offset 8)
///
/// ```
/// inner offset  size  field
/// 0                 Type = 0x31
/// 1                 Sequence: the strap's own counter
/// 2                 Metadata type: 1 START, 2 END, 3 COMPLETE
/// 3..6              Timestamp (u32 LE)
/// 7..12             Gap: unused (6 bytes, unexamined)
/// 13..16 (END only) Sector bytes (raw)
/// 17..20 (END only) Offset bytes (raw)
/// 21..23 (END only) Tail: 3 bytes, unexamined
/// ```
///
/// `Frame.raw` holds the whole frame, so frame offset = inner offset + 8:
/// meta at 10, timestamp at 11, sector at 21..24, offset at 25..28.
///
/// The END event's sector:offset bytes go *raw* into the 0x17 ACK,
/// uninterpreted. So this parser keeps them raw: the fields are the raw
/// bytes, ready to paste into an ACK.
public struct HistoryEvent: Equatable, Sendable {
    /// What the event says about the sync.
    public enum Meta: UInt8, Sendable {
        /// A burst is starting.
        case start = 1
        /// A burst ended; the app must ACK its sector:offset (0x17) for the
        /// strap to send the next burst.
        case end = 2
        /// All data has been sent. The dump is complete.
        case complete = 3
    }

    /// The strap's own sequence counter for this event.
    public let seq: UInt8

    /// START, END or COMPLETE.
    public let meta: Meta

    /// When the strap says this happened: unix seconds, u32 LE.
    public let timestamp: UInt32

    /// The raw sector bytes of a HISTORY_END event, for the 0x17 ACK.
    /// Nil on START and COMPLETE, which do not carry them.
    public let sector: [UInt8]?

    /// The raw offset bytes of a HISTORY_END event, for the 0x17 ACK.
    public let offset: [UInt8]?

    /// The 9-byte params of a 0x17 HISTORICAL_DATA_RESULT ACK for this
    /// event: `[status 0x01, sector(4), offset(4)]`. Nil when this is not a HISTORY_END.
    public var ackParams: [UInt8]? {
        guard meta == .end, let sector, let offset else { return nil }
        return [0x01] + sector + offset
    }

    /// Parses a history event from a type-0x31 ``Frame``. Returns nil when
    /// the frame is too short or the metadata type is unknown.
    ///
    /// Offsets are frame offsets: the payload starts at frame byte 8, so
    /// inner[N] here is bytes[8 + N].
    public init?(frame: Frame) {
        let bytes = frame.raw
        guard bytes.count >= 15, let meta = Meta(rawValue: bytes[10]) else { return nil }
        self.seq = bytes[9]
        self.meta = meta
        self.timestamp = Frame.le32(bytes, 11)
        if meta == .end, bytes.count >= 29 {
            self.sector = Array(bytes[21..<25])
            self.offset = Array(bytes[25..<29])
        } else {
            self.sector = nil
            self.offset = nil
        }
    }

    /// The timestamp as a `Date`, for humans.
    public var date: Date {
        Date(timeIntervalSince1970: TimeInterval(timestamp))
    }
}
