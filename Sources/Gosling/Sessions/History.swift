import Foundation

/// A marker the strap sends around its stored records (frame type 0x31).
///
/// The strap sends its history in bursts of about 50 records. A START marker
/// opens a burst, an END marker closes it, and a COMPLETE marker says there
/// is nothing left.
///
/// ```
/// offset  size  field
/// 8       1     Type: 0x31
/// 9       1     Sequence
/// 10      1     1 START, 2 END, 3 COMPLETE
/// 11-14   4     Unix seconds, LE
/// 21-24   4     Sector (END only): the page to go on from, LE
/// 25-28   4     Offset (END only): the ring's lap, LE
/// last 4  4     CRC32
/// ```
///
/// An END can have `FF` in all eight bytes of sector and offset: a burst that
/// named no place. The five we looked into (December 2026 on a 5.0 and an MG,
/// January 2027 on an MG with firmware 50.41.1.0) held no records, only events
/// and console text or nothing at all. It is acked like any other. Twice in
/// the middle of a download the strap then went on with the very next page.
///
/// ``HistorySync`` reads these for you. Get one from a frame with
/// ``Frame/historyEvent``.
public struct HistoryEvent: Equatable, Sendable {
    /// What the marker says.
    public enum Meta: UInt8, Sendable {
        /// A burst of records follows.
        case start = 1
        /// The burst is over. The strap waits for its ack.
        case end = 2
        /// Every stored record has been sent.
        case complete = 3
    }

    /// The strap's sequence number for this frame (offset 9).
    public let seq: UInt8

    /// What the marker says (offset 10).
    public let meta: Meta

    /// The marker's time in unix seconds (offset 11).
    public let timestamp: UInt32

    /// On an END, the 4 raw sector bytes (offset 21). Nil on the other
    /// markers, and on an END too short to hold them.
    public let sector: [UInt8]?

    /// On an END, the 4 raw offset bytes (offset 25). Nil on the other
    /// markers, and on an END too short to hold them.
    public let offset: [UInt8]?

    /// The parameters of the ack (command 0x17) for this END: `01`, the
    /// sector bytes, the offset bytes. Nil when there is nothing to ack.
    ///
    /// Sending them lets the strap free the burst's records, so only do that
    /// with records you have stored. ``HistorySync`` sends them for you.
    public var ackParams: [UInt8]? {
        guard let sector, let offset else { return nil }
        return [0x01] + sector + offset
    }

    /// The marker's time as a `Date`.
    public var date: Date { Date(timeIntervalSince1970: TimeInterval(timestamp)) }

    /// Reads a marker from a frame. Nil when the frame is of another type,
    /// too short, or carries a marker other than the three known ones.
    public init?(frame: Frame) {
        let bytes = frame.raw
        let bodyEnd = bytes.count - 4 // the CRC32 is not part of the marker
        guard frame.kind == .historyEvent, bodyEnd >= 15,
              let meta = Meta(rawValue: bytes[10]) else { return nil }
        self.seq = bytes[9]
        self.meta = meta
        self.timestamp = Frame.le32(bytes, 11)
        if meta == .end, bodyEnd >= 29 {
            self.sector = Array(bytes[21..<25])
            self.offset = Array(bytes[25..<29])
        } else {
            self.sector = nil
            self.offset = nil
        }
    }
}

/// One download of the strap's stored history.
///
/// The strap stores about one record a second, some 86,400 a day, and keeps
/// about 20 days. ``Strap/syncHistory()`` starts a download and returns the
/// session that runs it. Set ``onEvent`` right away, in the same function:
///
/// ```swift
/// let session = strap.syncHistory()
/// session.onEvent = { event in
///     switch event {
///     case .record(let packet):         store.add(packet)
///     case .unparsedRecord(let frame):  store.addRaw(frame.raw)
///     case .damagedFrame(let bytes):    store.addDamaged(bytes)
///     case .complete(let records):      print("done, \(records) records")
///     case .burstDamaged, .linkDropped, .stalled:
///         break // over for now: sync again later
///     case .burstStart, .burstEnd, .superseded:
///         break
///     }
/// }
/// ```
///
/// At about 50 records a second, a day of history takes about half an hour. It
/// can go faster: an MG sent an iPhone 16,881 records in 118 seconds.
///
/// # Nothing is lost
///
/// The strap sends its records in bursts of about 50 and waits after each one
/// for an ack. **Only the ack lets the strap free the records.** Whatever is
/// not acked stays on the strap and comes again in the next session. So:
///
/// - Every record of a burst reaches ``onEvent`` before the burst is acked. A
///   record Gosling can't read arrives as ``Event/unparsedRecord(_:)``.
/// - A burst that arrived damaged is not acked. The session ends with
///   ``Event/burstDamaged`` and the next one gets the burst again. If the same
///   burst arrives damaged a second time, it is acked: its bytes have been
///   handed over as ``Event/damagedFrame(_:)``, and one bad record must not
///   block all later history.
/// - A burst that may only be incomplete is refused as well, without a
///   ``Event/damagedFrame(_:)``: after damage before the first START, when a
///   START is missing, or when the first few bytes of a frame are still
///   waiting for the rest. It is not accepted until it arrives whole.
/// - You can stop at any moment, with ``abort()`` or by dropping the link.
///
/// A session counts only the bursts whose START marker it saw. Records and
/// damaged bytes that arrive before the first START are left over from an
/// earlier download: the session neither reports nor acks them, and the strap
/// sends the records again in a burst of their own. The records still reach
/// ``Strap/onFrame``, like every intact frame. After the first burst, records
/// and an END that come without a START mean that the START was lost, and the
/// burst is refused as damaged. One exception: the END of the last acked burst
/// once more, with nothing new since, means the strap missed the ack. It is
/// acked again, or ignored while you still hold the ack.
///
/// The other side of this: **the same record can arrive twice**, when a
/// session ended before its burst was acked. To skip the ones you have, compare
/// the kind of record, ``DataPacket/recordIndex`` and the time together. The
/// index alone is not enough: every kind of record of one second has the same.
///
/// # Acking only what is saved
///
/// By default a burst is acked as soon as your ``onEvent`` has returned from
/// ``Event/burstEnd``. If your store saves later than that, set ``holdAcks``
/// and ack the burst yourself once it is saved:
///
/// ```swift
/// let session = strap.syncHistory()
/// session.holdAcks = true
/// session.onEvent = { [weak session] event in
///     switch event {
///     case .record(let packet):
///         batch.append(packet)
///     case .burstEnd:
///         let records = batch
///         batch = []
///         Task {
///             do {
///                 try await store.save(records)
///                 session?.acknowledgeBurst()
///             } catch {
///                 session?.abort() // not acked: the strap keeps them
///             }
///         }
///     default:
///         break
///     }
/// }
/// ```
///
/// # Downloading in sittings
///
/// Weeks of history can be split up with ``stopAfterRecords``:
///
/// ```swift
/// let session = strap.syncHistory()
/// session.stopAfterRecords = 10_000 // about three minutes
/// ```
///
/// The session finishes the burst in which it reaches the number, acks it and
/// ends with ``Event/complete(records:)``. The next ``Strap/syncHistory()``
/// goes on from there. If `records` is below the number you set, there was
/// nothing left to download.
///
/// # Showing progress
///
/// ``progress`` says how far the download is. It changes with every
/// ``Event/burstEnd``:
///
/// ```swift
/// case .burstEnd:
///     if let progress = session.progress {
///         bar.value = progress.fraction
///     }
/// ```
///
/// # Reading without removing
///
/// Set ``keepsRecords`` to leave the history on the strap for another app:
///
/// ```swift
/// let session = strap.syncHistory()
/// session.keepsRecords = true
/// ```
///
/// The strap has no such mode. It sends the next burst only after an ack, so
/// Gosling acks as usual and at the end puts the strap's bookmark back to
/// where it was. The strap then serves the same records again. Good to know:
///
/// - **To stop early, set ``stopAfterRecords`` to 0**, also while the download
///   runs. The session finishes its burst, puts the bookmark back and ends with
///   ``Event/complete(records:)``. The next session starts at the beginning
///   again, so skip the records you have.
/// - **After ``abort()`` or a dropped link the bookmark can stay where it was
///   at that moment.** Gosling sends the old one before an abort, but in the
///   middle of a burst the strap did not take it. The next session with
///   ``keepsRecords`` on the same ``Strap`` goes on from there and puts the
///   first bookmark back at its end. To survive a restart of your app, save
///   ``bookmark`` and set it on the next session.
/// - **The last seconds may stay out.** The session ends at the page the strap
///   was writing when it began. What is newer comes next time.
/// - **Check ``isBookmarkBack``** at the end.
/// - The strap writes over its oldest pages in time, read or not.
///
/// > Note: Tried on one MG, from an iPhone (2026-12-30). Six of six
/// > downloads that ended with ``Event/complete(records:)`` put the bookmark
/// > back: one of everything (16,881 records), and one stopped early with
/// > ``stopAfterRecords`` at 0. Two repaired a bookmark that an ``abort()`` or
/// > a dropped link had left behind. A 5.0 is untried.
///
/// # When the strap goes quiet
///
/// If the strap sends no history, and no answer to the session's request for
/// it, for about 30 seconds while the session waits, it ends with
/// ``Event/stalled``. Time in which your app was suspended
/// does not count, and neither does time the strap spends waiting for
/// ``acknowledgeBurst()``.
///
/// > Note: Seen once on a real strap (a 5.0, 2026-12-30): the app was killed in
/// > the middle of a burst, and the sync after it stalled. The next one, 25
/// > seconds later, brought everything.
@MainActor public final class HistorySync {
    /// What happens during a session.
    ///
    /// ``complete(records:)``, ``burstDamaged``, ``linkDropped``,
    /// ``stalled`` and ``superseded`` end the session: at most one of them
    /// comes, once, as the last event.
    public enum Event: Equatable, Sendable {
        /// The strap starts a burst.
        case burstStart
        /// One stored record.
        case record(DataPacket)
        /// A stored record that arrived intact but that Gosling can't decode.
        /// Keep its ``Frame/raw`` bytes: the strap frees it with the rest of
        /// the burst.
        case unparsedRecord(Frame)
        /// Bytes that arrived damaged: a frame with a wrong checksum, or a
        /// part of one. The burst they belong to is not acked the first time
        /// (see ``burstDamaged``). Keep them if you want to be thorough: when
        /// the burst is damaged again they are all there is.
        case damagedFrame([UInt8])
        /// A burst is over and all its records have been handed over. The ack
        /// goes out when your handler returns, or with ``holdAcks`` when you
        /// call ``HistorySync/acknowledgeBurst()``.
        case burstEnd
        /// A burst arrived with something missing. It was not acked and the
        /// session is over. Call ``Strap/syncHistory()`` to get it again.
        case burstDamaged
        /// The session is done: the strap has nothing left, or
        /// ``HistorySync/stopAfterRecords`` was reached. The value is
        /// ``HistorySync/recordCount``.
        case complete(records: Int)
        /// The link is gone, or there was none when the session started.
        case linkDropped
        /// The strap sent no history for about 30 seconds. Nothing is lost:
        /// call ``Strap/syncHistory()`` to try again. With ``keepsRecords`` it
        /// also comes when a burst is over and the strap has not said where
        /// its bookmark is: that burst is not acked.
        case stalled
        /// Something else took the strap over: a newer
        /// ``Strap/syncHistory()``, or a command that stops the download
        /// (``Strap/abortHistoricalTransmits()``,
        /// ``Strap/armRawStream(members:)``). What was not acked stays on the
        /// strap.
        case superseded
    }

    /// Your handler for what happens in the session. It runs on the main
    /// actor, once per event, at the moment the event happens.
    ///
    /// You may call ``abort()``, ``acknowledgeBurst()`` and
    /// ``Strap/syncHistory()`` from inside it.
    public var onEvent: ((Event) -> Void)?

    /// How many records were handed over as ``Event/record(_:)``.
    public private(set) var recordCount = 0

    /// How many records were handed over as ``Event/unparsedRecord(_:)``. Not
    /// part of ``recordCount``.
    public private(set) var unparsedRecordCount = 0

    /// Ends the session at the first burst end where ``recordCount`` is at
    /// least this. Nil, the default, downloads everything.
    ///
    /// The burst is finished and acked first (with ``holdAcks``: once you ack
    /// it), so ``recordCount`` can end up higher than this by less than one
    /// burst, and even a very small number makes progress.
    public var stopAfterRecords: Int?

    /// Whether you ack the bursts yourself. Default false.
    ///
    /// When true, every ``Event/burstEnd`` pauses the download: the next burst
    /// comes only after your ``acknowledgeBurst()``. Set it right after
    /// ``Strap/syncHistory()``.
    public var holdAcks = false

    /// Whether the history stays on the strap: at the end the strap's bookmark
    /// is put back. Default false. Set it right after ``Strap/syncHistory()``.
    /// See "Reading without removing" above.
    public var keepsRecords = false { didSet { chooseBookmark() } }

    /// Where the strap's bookmark was when the download began, and where
    /// ``keepsRecords`` puts it back. Nil until the strap has said so.
    ///
    /// Set it right after ``Strap/syncHistory()`` to finish a download that
    /// was cut off before the bookmark was back. One the strap can't go back
    /// to is ignored: ahead of where the download began, or so old that the
    /// strap has written over it.
    public var bookmark: HistoryBookmark? {
        get { checkedBookmark ?? wantedBookmark }
        set {
            wantedBookmark = newValue
            chooseBookmark()
        }
    }

    /// Whether the strap has confirmed that its bookmark is where
    /// ``bookmark`` says. Only checked with ``keepsRecords``, when the download
    /// is complete. False means that another app may miss what you read, until
    /// the next session with ``keepsRecords`` puts it right.
    public private(set) var isBookmarkBack = false

    /// What the strap had stored when the download began. Nil until its reply
    /// is in, which is before the first burst.
    public private(set) var range: HistoryRange?

    /// How far the download is, up to what the strap had when it began. Nil as
    /// long as ``range`` is.
    public var progress: HistoryProgress? {
        guard let range else { return nil }
        let waiting = range.pagesWaiting
        let left = max(0, range.pagesLeft(after: reached ?? range.bookmark))
        let fraction = waiting == 0 ? 1 : max(0, 1 - Double(left) / Double(waiting))
        var seconds: TimeInterval?
        if let newest = range.newest, let from = reachedTime ?? range.oldest {
            seconds = left == 0 ? 0 : max(0, newest.timeIntervalSince(from))
        }
        return HistoryProgress(fraction: fraction, historyLeft: seconds)
    }

    /// Whether a burst is waiting for its ack.
    public var hasPendingAck: Bool { heldAck != nil }

    /// Whether the session is over. A finished session sends nothing and
    /// reports nothing any more; its counters stay readable.
    public private(set) var finished = false

    // MARK: Between Strap and the session

    /// The ack parameters of the bursts earlier sessions refused. One that is
    /// damaged again is accepted.
    var toleratedBursts: Set<[UInt8]> = []

    /// Called with the ack parameters of a burst this session refuses.
    var onRefusal: (([UInt8]) -> Void)?

    /// A bookmark an earlier session could not put back.
    var inheritedBookmark: HistoryBookmark?

    /// The bookmark a later session still has to put back, if any.
    var owedBookmark: HistoryBookmark? { keepsRecords && bookmarkMoved && !isBookmarkBack ? checkedBookmark : nil }

    /// Whether this session moved the strap's bookmark with an ack.
    private(set) var hasAcked = false

    /// Called when the session ends, before its last event goes out, so that
    /// a new session can be started from inside that event.
    var onFinished: (() -> Void)?

    /// Called when the strap has gone quiet, well before the session gives
    /// up. ``Strap`` then hands over what is stuck in its frame buffers.
    var onQuiet: (() -> Void)?

    private let send: (UInt8, [UInt8]) -> Void

    // MARK: Where the download stands

    private enum Stage {
        /// No START seen yet. Frames that arrive now are left over from an
        /// earlier download.
        case beforeFirstBurst
        /// Between a START and its END.
        case inBurst
        /// After an END.
        case betweenBursts
    }

    private var stage = Stage.beforeFirstBurst
    /// Something of the current burst, or of the one about to start, was lost.
    private var lossSeen = false
    /// Bytes arrived damaged before the first START. The START may have been
    /// stuck behind them in a buffer, and then records that were skipped as
    /// left over belong to the first burst after all. Never cleared: the first
    /// burst is refused, and the next session starts clean.
    private var startMayBeLate = false
    /// Something that may be a record was still incomplete at a burst's end.
    private var doubtSeen = false
    private var heldAck: [UInt8]?
    /// The ack parameters of the last burst this session accepted.
    private var lastAccepted: [UInt8]?
    /// A record arrived after an END, without a START.
    private var strayRecordSeen = false
    /// A COMPLETE that arrived while an ack was held.
    private var completeWaiting = false
    /// Where the strap's bookmark is now, as far as we know.
    private var strapBookmark: HistoryBookmark?
    /// The bookmark the app asked for, not checked.
    private var wantedBookmark: HistoryBookmark?
    /// The one to put back, checked against ``range``. Only this one is sent.
    private var checkedBookmark: HistoryBookmark?
    /// The end of the last burst that was handed over, and its last record.
    private var reached: HistoryBookmark?
    private var reachedTime: Date?
    private var lastRecordTime: Date?
    /// Whether the download was already asked for once more.
    private var askedAgain = false
    /// The same, after a download that was over before it named a place.
    private var askedAgainAfterNothing = false
    /// An END came before the first START. Right after an interrupted burst
    /// the strap can send that burst's END again and then wait, without its
    /// records. Seen on an MG (1 of 667 recorded downloads) and on a 5.0 whose
    /// app was killed in the middle of a burst (2026-12-30, twice in two tries,
    /// the END came two times each). Asking again with 0x14 and 0x16 alone did
    /// not help on the 5.0. On the MG an ack with an older bookmark came first,
    /// and the history followed at once.
    private var earlyEndSeen = false

    /// Putting the bookmark back once everything has been read.
    private enum Return {
        case no
        /// A new download was asked for. Its first END is the moment.
        case waitingForEnd
        /// It was sent. The strap was asked where its bookmark is.
        case waitingForReply
    }

    private var returning = Return.no
    private var returnTries = 0

    /// - Parameters:
    ///   - send: writes a command with its parameters to the strap.
    ///   - watch: the clock and the limit for a strap that goes quiet.
    init(send: @escaping (UInt8, [UInt8]) -> Void, watch: SilenceWatch = SilenceWatch()) {
        self.send = send
        self.watch = watch
    }

    /// Asks the strap for its history.
    func start() {
        guard !finished else { return }
        send(Command.abortDump, [0x00]) // an unfinished dump would get in the way
        send(Command.dataRange, [])
        send(Command.startDump, [0x00]) // without the 00 no records come
        startWatching()
    }

    private enum Command {
        static let abortDump: UInt8 = 0x14
        static let startDump: UInt8 = 0x16
        static let acknowledge: UInt8 = 0x17
        static let dataRange: UInt8 = 0x22
    }

    // MARK: What the app can do

    /// Stops the download. Safe at any moment: records that were not acked
    /// stay on the strap. No event follows. Does nothing on a finished session.
    ///
    /// With ``keepsRecords``, set ``stopAfterRecords`` to 0 instead. In the
    /// middle of a burst the strap does not take its old bookmark back, and the
    /// records you acked stay behind it until the next session with
    /// ``keepsRecords`` has completed.
    public func abort() {
        guard !finished else { return }
        stopDump()
        finish(with: nil)
    }

    /// Acks the burst that is waiting, after you have saved its records. The
    /// strap then frees them and sends the next burst.
    ///
    /// Only needed with ``holdAcks``.
    ///
    /// - Returns: true when an ack was sent. False when no burst is waiting,
    ///   which is also the case once the session is over: the strap then
    ///   still has the records and sends them again next time.
    @discardableResult
    public func acknowledgeBurst() -> Bool {
        guard !finished, let params = heldAck else { return false }
        heldAck = nil
        let capReached = stopAfterRecords.map { recordCount >= $0 } ?? false
        // Nil for a burst that names no place: its ack moves nothing, and the
        // strap waits for it before it goes on.
        let mark = HistoryBookmark(ackParams: params)
        if keepsRecords {
            guard let range, checkedBookmark != nil else {
                // No bookmark to go back to, so an ack would free the records.
                stopDump()
                finish(with: .stalled)
                return false
            }
            let allRead = mark.map { range.pagesLeft(after: $0) <= 0 } ?? false
            if capReached || allRead || (completeWaiting && !endedWithNothing) {
                putBookmarkBack(dumpIsOpen: !completeWaiting)
                return true
            }
        }
        send(Command.acknowledge, params)
        if let mark {
            hasAcked = true
            strapBookmark = mark
        }
        if completeWaiting, endedWithNothing {
            completeWaiting = false
            askAfterNothing()
        } else if completeWaiting {
            finish(with: .complete(records: recordCount))
        } else if capReached {
            send(Command.abortDump, [0x00])
            finish(with: .complete(records: recordCount))
        } else {
            startWatching()
        }
        return true
    }

    // MARK: What Strap reports

    /// Whether no burst has started yet, so that everything received so far is
    /// left over from an earlier download.
    var awaitsFirstBurst: Bool { stage == .beforeFirstBurst }

    /// Takes one intact frame. Frames that are not history are ignored, except
    /// that an answer to the request for history shows the strap is there.
    func take(_ frame: Frame) {
        guard !finished else { return }
        if returning != .no { return takeWhileReturning(frame) }
        switch frame.kind {
        case .response:
            if range == nil, let range = HistoryRange(frame: frame) { takeRange(range) }
            if [Command.dataRange, Command.startDump].contains(frame.command) { heardFromStrap = true }
        case .data:
            heardFromStrap = true
            takeRecord(frame)
        case .historyEvent:
            let marker = frame.historyEvent
            if let marker, isRepeatedEnd(marker) {
                // Not a sign of life: a strap that only repeats itself must
                // still run into the limit.
                doubtSeen = false // it was about this END, not about the next burst
                if heldAck == nil, let params = marker.ackParams { send(Command.acknowledge, params) }
                return
            }
            // Neither is an END before the first START, for the same reason.
            if stage != .beforeFirstBurst || marker?.meta != .end { heardFromStrap = true }
            guard let marker else { return }
            switch marker.meta {
            case .start: beginBurst()
            case .end: endBurst(ackParams: marker.ackParams)
            case .complete: endOfHistory()
            }
        default:
            break
        }
    }

    /// Takes bytes that arrived damaged, on any characteristic. What they
    /// were can't be known, so they count as a loss in the current burst, or
    /// between two bursts in the next one: they may have been its START.
    ///
    /// Before the first START they are not reported: they are left over from an
    /// earlier download, or they held up the START (`startMayBeLate`).
    func takeDamage(_ bytes: [UInt8]) {
        guard !finished, returning == .no else { return }
        guard stage != .beforeFirstBurst else {
            startMayBeLate = true
            return
        }
        heardFromStrap = true
        lossSeen = true
        onEvent?(.damagedFrame(bytes))
    }

    /// Something that may be a record of this burst is still incomplete in a
    /// buffer. The burst is refused, also the second time: its bytes are not
    /// handed over, because the rest may still come.
    func takeDoubt() {
        guard !finished, stage != .beforeFirstBurst else { return }
        doubtSeen = true
    }

    /// Ends the session because the link is gone.
    func endForLostLink() {
        finish(with: .linkDropped)
    }

    /// Ends the session because something else stops its download. Sends no
    /// abort: whoever calls this sends its own, after ``prepareToGiveWay()``.
    func giveWay() {
        finish(with: .superseded)
    }

    /// Puts the bookmark back while the download is still open. To be called
    /// before the abort that stops it.
    func prepareToGiveWay() {
        if !finished { sendBookmarkIfMoved() }
    }

    // MARK: The bookmark

    private func takeRange(_ new: HistoryRange) {
        range = new
        strapBookmark = new.bookmark
        chooseBookmark()
    }

    /// Never one ahead of where the download began: sent as an ack, it would
    /// free records nobody has read.
    private func chooseBookmark() {
        guard let range else { return }
        let candidates = [wantedBookmark, keepsRecords ? inheritedBookmark : nil]
        checkedBookmark = candidates.compactMap { $0 }.first(where: range.canGoBack(to:)) ?? range.bookmark
    }

    private var bookmarkMoved: Bool { checkedBookmark != nil && strapBookmark != checkedBookmark }

    /// The strap only takes an older bookmark while a download is open. After
    /// an END it always did. In the middle of a burst it did not, the one time
    /// that was tried (an MG, 2026-12-30, with 0x14 right behind it): it is
    /// sent there all the same, and stays owed until the strap confirms it.
    private func sendBookmarkIfMoved() {
        guard keepsRecords, bookmarkMoved, stage != .beforeFirstBurst,
              let checkedBookmark else { return }
        send(Command.acknowledge, checkedBookmark.ackParams)
    }

    private func stopDump() {
        sendBookmarkIfMoved()
        send(Command.abortDump, [0x00])
    }

    /// The last step of a download that keeps its records. The last burst is
    /// not acked: the old bookmark goes out in its place.
    private func putBookmarkBack(dumpIsOpen: Bool) {
        guard bookmarkMoved else {
            isBookmarkBack = true
            send(Command.abortDump, [0x00])
            finish(with: .complete(records: recordCount))
            return
        }
        if dumpIsOpen { sendBookmarkAndAsk() } else { openDumpToReturn() }
        startWatching()
    }

    private func sendBookmarkAndAsk() {
        sendBookmarkIfMoved()
        askWhereItIs()
    }

    private func askWhereItIs() {
        returning = .waitingForReply
        returnTries += 1
        send(Command.abortDump, [0x00])
        send(Command.dataRange, [])
    }

    private func openDumpToReturn() {
        returning = .waitingForEnd
        send(Command.startDump, [0x00])
    }

    /// Records that arrive now were already handed over, or stay for next time.
    private func takeWhileReturning(_ frame: Frame) {
        if let marker = frame.historyEvent, returning == .waitingForEnd {
            heardFromStrap = true
            if marker.meta == .end { sendBookmarkAndAsk() }
            // Nothing to serve, or the COMPLETE of the download before.
            if marker.meta == .complete { askWhereItIs() }
        } else if returning == .waitingForReply, let now = HistoryRange(frame: frame) {
            heardFromStrap = true
            strapBookmark = now.bookmark
            if now.bookmark == checkedBookmark {
                isBookmarkBack = true
                finish(with: .complete(records: recordCount))
            } else if returnTries < 3 {
                openDumpToReturn()
            } else {
                finish(with: .complete(records: recordCount))
            }
        }
    }

    // MARK: The bursts

    private func takeRecord(_ frame: Frame) {
        // A record without a START before it is left over from an earlier
        // download. It is not acked here, so it stays on the strap and comes
        // again in a burst of its own.
        guard stage != .beforeFirstBurst else { return }
        if stage == .betweenBursts { strayRecordSeen = true }
        // Every kind of record has its unix seconds at offset 15.
        if frame.raw.count >= 23 {
            lastRecordTime = Date(timeIntervalSince1970: TimeInterval(Frame.le32(frame.raw, 15)))
        }
        if let packet = frame.dataPacket {
            recordCount += 1
            onEvent?(.record(packet))
        } else {
            unparsedRecordCount += 1
            onEvent?(.unparsedRecord(frame))
        }
    }

    private func beginBurst() {
        // A loss seen before this START stays on record, also when the last
        // burst never got its END: this START may have been held up in a
        // buffer, and then the loss belongs to its burst.
        stage = .inBurst
        onEvent?(.burstStart)
    }

    /// Whether this is the END of the last accepted burst once more, with
    /// nothing new since. The strap then missed the ack, or repeats itself
    /// while the app is still saving. Its records are the ones already handed
    /// over, so acking again (once the app has acked) frees nothing else.
    private func isRepeatedEnd(_ marker: HistoryEvent) -> Bool {
        guard marker.meta == .end, stage == .betweenBursts, !lossSeen, !strayRecordSeen,
              let params = marker.ackParams else { return false }
        return params == lastAccepted
    }

    private func endBurst(ackParams: [UInt8]?) {
        // The END of a burst that began before this session. Its records were
        // not handed over, so it must not be acked.
        guard stage != .beforeFirstBurst else {
            earlyEndSeen = true
            return
        }
        // Something may be missing that was not handed over. Refused, and
        // remembered only when there was real damage too: that memory is for
        // bursts whose damaged bytes the app has.
        if startMayBeLate || doubtSeen {
            refuseBurst(ackParams: lossSeen ? ackParams : nil)
            return
        }
        // Later on, an END without a START means the START was lost.
        let lost = lossSeen || stage == .betweenBursts
        // The strap never closes a burst while an earlier one waits for its
        // ack. If it did, the app's ack for the first would free the second.
        let mixedUp = heldAck != nil && heldAck != ackParams
        guard let ackParams, !mixedUp, !lost || toleratedBursts.contains(ackParams) else {
            refuseBurst(ackParams: lossSeen ? ackParams : nil)
            return
        }
        stage = .betweenBursts
        lossSeen = false
        strayRecordSeen = false
        lastAccepted = ackParams
        heldAck = ackParams
        if let mark = HistoryBookmark(ackParams: ackParams) {
            reached = mark
            reachedTime = lastRecordTime
        }
        stopWatching() // the strap now waits for us
        onEvent?(.burstEnd)
        // The handler may have acked, or ended the session: then nothing is
        // held any more and this does nothing.
        if !holdAcks { acknowledgeBurst() }
    }

    private func refuseBurst(ackParams: [UInt8]?) {
        stopDump()
        if let ackParams { onRefusal?(ackParams) }
        finish(with: .burstDamaged)
    }

    private func endOfHistory() {
        if startMayBeLate || (stage == .inBurst && (lossSeen || doubtSeen)) {
            // The lost bytes may have been this burst's END.
            refuseBurst(ackParams: nil)
        } else if heldAck != nil {
            completeWaiting = true // the last burst can still be acked
        } else if endedWithNothing {
            askAfterNothing()
        } else if keepsRecords, bookmarkMoved, stage != .beforeFirstBurst {
            putBookmarkBack(dumpIsOpen: false)
        } else {
            isBookmarkBack = keepsRecords && checkedBookmark != nil && !bookmarkMoved
            finish(with: .complete(records: recordCount))
        }
    }

    /// Whether the strap says it is done, while no burst named a place and its
    /// own numbers say that history is waiting. Believed the second time.
    ///
    /// Another project reported it for 50.44.1.0: the first download after the
    /// bookmark was put back is empty.
    private var endedWithNothing: Bool {
        !askedAgainAfterNothing && reached == nil && (range?.pagesWaiting ?? 0) > 1
    }

    private func askAfterNothing() {
        askedAgainAfterNothing = true
        stage = .beforeFirstBurst
        send(Command.startDump, [0x00])
        startWatching()
    }

    private func finish(with event: Event?) {
        guard !finished else { return }
        finished = true
        heldAck = nil
        stopWatching()
        onFinished?()
        if let event { onEvent?(event) }
    }

    // MARK: A strap that goes quiet

    private let watch: SilenceWatch
    private var heardFromStrap = false
    private var quietChecks = 0
    /// Goes up with every start and stop, so that a check planned before is
    /// recognised as old.
    private var watchRun = 0

    private func startWatching() {
        watchRun += 1
        heardFromStrap = false
        quietChecks = 0
        planCheck()
    }

    private func stopWatching() {
        watchRun += 1
    }

    private func planCheck() {
        let run = watchRun
        let due = watch.now() + watch.checkInterval
        watch.after(watch.checkInterval) { [weak self] in
            self?.check(run: run, due: due)
        }
    }

    private func check(run: Int, due: TimeInterval) {
        guard run == watchRun, !finished else { return }
        // A late check means the process was asleep or busy, and history may
        // be waiting to be delivered. That stretch says nothing about the
        // strap, so it is not counted.
        if watch.now() - due <= watch.tolerance {
            if !heardFromStrap {
                onQuiet?() // may deliver frames, and may end the session
                guard run == watchRun, !finished else { return }
            }
            if stage == .beforeFirstBurst, earlyEndSeen, !askedAgain {
                askedAgain = true
                // The strap seems to wait for an ack of that burst. Its own
                // bookmark serves as one: it moves nothing, so it frees nothing.
                // Never the END's token: that would free records nobody has.
                if let range { send(Command.acknowledge, range.bookmark.ackParams) }
                send(Command.abortDump, [0x00])
                send(Command.startDump, [0x00])
            }
            quietChecks = heardFromStrap ? 0 : quietChecks + 1
            heardFromStrap = false
            if quietChecks >= SilenceWatch.checksPerLimit {
                let allRead = returning != .no
                stopDump()
                finish(with: allRead ? .complete(records: recordCount) : .stalled)
                return
            }
        }
        planCheck()
    }
}

/// The clock, the timer and the limit ``HistorySync`` uses to notice that the
/// strap has gone quiet. Tests put their own clock in.
///
/// The limit is counted in several short checks and not with one long timer:
/// a short check that comes late shows that the process slept.
struct SilenceWatch {
    /// How many quiet checks in a row make a stall.
    static let checksPerLimit = 6

    /// Seconds without history before the session gives up. The strap may be
    /// quiet for up to one check longer than this.
    var limit: TimeInterval = 30

    /// Seconds on a clock that keeps running while the device sleeps.
    var now: @MainActor () -> TimeInterval = {
        let time = SilenceWatch.origin.duration(to: .now).components
        return TimeInterval(time.seconds) + TimeInterval(time.attoseconds) / 1e18
    }

    /// Runs a closure on the main actor after some seconds.
    var after: @MainActor (TimeInterval, @escaping @MainActor () -> Void) -> Void = { delay, action in
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            MainActor.assumeIsolated { action() }
        }
    }

    var checkInterval: TimeInterval { limit / TimeInterval(Self.checksPerLimit) }

    /// How late a check may come and still count.
    var tolerance: TimeInterval { checkInterval / 5 }

    private static let origin = ContinuousClock.now
}
