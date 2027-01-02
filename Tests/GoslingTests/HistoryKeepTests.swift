import XCTest
@testable import Gosling

/// Reading without removing, and the progress of a download, against a
/// made-up strap. That a bookmark moves back on an older ack, only while a
/// download is open, is another project's report (UNKNOWNS.md): these tests
/// show what Gosling does if it is so, and if it is not.
@MainActor
final class HistoryKeepTests: XCTestCase {
    /// Serves one burst per page from its bookmark and moves it on an ack.
    @MainActor private final class FakeStrap {
        static let ring: Int64 = 131_072
        var mark: Int64, write: Int64
        var goesBack = true, emptyAfterGoingBack = false, silentAfterGoingBack = false
        var damagedPages: Set<Int64> = []
        var completeAt: Int64?
        /// Bursts without records, whose END names no place, before the next page.
        var placeless = 0
        /// How many downloads are over right after such a burst.
        var overAfterPlaceless = 0
        private var placelessOpen = false
        private(set) var log: [(command: UInt8, params: [UInt8])] = []
        private var open = false, skip = false, mute = false
        private var inbox: [(UInt8, [UInt8])] = []
        var session: HistorySync!
        var linkUp = true

        init(mark: Int64, pages: Int64) { self.mark = mark; write = mark + pages }

        func bookmark(_ position: Int64) -> HistoryBookmark {
            HistoryBookmark(page: UInt32(position % Self.ring), lap: UInt32(position / Self.ring))
        }
        func receive(_ command: UInt8, _ params: [UInt8]) { log.append((command, params)); inbox.append((command, params)) }

        func run() {
            while linkUp, !inbox.isEmpty {
                let (command, params) = inbox.removeFirst()
                switch command {
                case 0x14: open = false
                case 0x16: burst()
                case 0x17 where placelessOpen && params.dropFirst().allSatisfy { $0 == 0xFF }:
                    placelessOpen = false
                    if overAfterPlaceless > 0 { overAfterPlaceless -= 1; open = false; give(marker(3)) } else { burst() }
                case 0x17 where open && !placelessOpen:
                    let new = HistoryBookmark(ackParams: params)!.position(capacity: UInt32(Self.ring))
                    if new > mark { mark = new; burst() } else if goesBack {
                        mark = new; open = false; skip = emptyAfterGoingBack; mute = silentAfterGoingBack
                    }
                case 0x22 where !mute: give(rangeFrame())
                default: break
                }
            }
        }
        private func give(_ frame: Frame) { if linkUp { session.take(frame) } }
        private func burst() {
            if skip || mark > write { skip = false; open = false; give(marker(3)); return }
            open = true
            give(marker(1))
            if placeless > 0 {
                placeless -= 1
                placelessOpen = true
                give(marker(2, HistoryBookmark(page: .max, lap: .max)))
                return
            }
            if damagedPages.contains(mark) { session.takeDamage([0xAA, 0x01, 0x00]) }
            for i in 0..<3 { give(record(second: UInt32(mark * 14 + Int64(i)))) }
            give(marker(2, bookmark(mark + 1)))
            if completeAt == mark { completeAt = nil; give(marker(3)) }
        }
        func rangeFrame(result: UInt8 = 1) -> Frame {
            func le(_ v: UInt32) -> [UInt8] { (0..<4).map { UInt8(truncatingIfNeeded: v >> (8 * $0)) } }
            let at = bookmark(mark)
            var body: [UInt8] = [1, 0, 0, 0, 0] + le(at.page) + le(bookmark(write).page) + le(at.page) + le(at.lap)
            body += le(UInt32(Self.ring)) + [UInt8](repeating: 0, count: 24)
            body += le(UInt32(mark * 14)) + le(0) + le(UInt32(write * 14)) + le(0)
            return makeTestFrame(payload: [0x24, 0, 0x22, 0, result] + body)
        }
        private func marker(_ meta: UInt8, _ at: HistoryBookmark? = nil) -> Frame {
            makeTestFrame(payload: [0x31, 0, meta] + [UInt8](repeating: 0, count: 10) + (at.map { Array($0.ackParams.dropFirst()) } ?? []) + [0, 0, 0, 0])
        }
        private func record(second: UInt32) -> Frame {
            var payload = HistoricalTestBytes.payload()
            for i in 0..<4 { payload[7 + i] = UInt8(truncatingIfNeeded: second >> (8 * i)) }
            return makeTestFrame(payload: payload)
        }
    }

    @MainActor private final class Clock {
        var now: TimeInterval = 0
        var checks: [@MainActor () -> Void] = []
        func tick(_ watch: SilenceWatch) {
            now += watch.checkInterval
            let due = checks
            checks = []
            for check in due { check() }
        }
    }

    private var events: [HistorySync.Event] = []
    private var times: [UInt32] = []

    private func sync(_ strap: FakeStrap, keep: Bool = true, inherit: HistoryBookmark? = nil,
                      _ set: (HistorySync) -> Void = { _ in }) -> HistorySync {
        let session = HistorySync(send: { strap.receive($0, $1) })
        strap.session = session
        session.inheritedBookmark = inherit
        events = []; times = []
        session.onEvent = { [unowned self] event in
            events.append(event)
            if case .record(let packet) = event { times.append(Frame.le32(packet.rawFrame, 15)) }
        }
        session.keepsRecords = keep
        set(session)
        session.start()
        return session
    }

    /// Seen on an MG with 50.41.1.0 (2027-01-02): such a burst came first, was
    /// taken for the end, and "complete, 0 records" was reported with about 600
    /// pages waiting. That an ack makes the strap go on is from an MG capture of
    /// 2026-12-15, where the next END was one page further both times.
    func testABurstThatNamesNoPlaceDoesNotEndTheDownload() {
        for keep in [true, false] {
            for over in [0, 1] {
                let strap = FakeStrap(mark: 9001, pages: 8)
                strap.placeless = 1
                strap.overAfterPlaceless = over
                let session = sync(strap, keep: keep)
                strap.run()
                XCTAssertEqual(session.recordCount, keep ? 24 : 27, "keep \(keep), over \(over)")
                XCTAssertEqual(events.last, .complete(records: session.recordCount))
                XCTAssertEqual(strap.mark, keep ? 9001 : 9010)
                XCTAssertEqual(session.isBookmarkBack, keep)
            }
        }
    }

    func testAStrapThatKeepsSendingNothingIsBelievedTheSecondTime() {
        for hold in [false, true] {
            let strap = FakeStrap(mark: 9001, pages: 8)
            strap.placeless = 9
            strap.overAfterPlaceless = 9
            let session = sync(strap) { $0.holdAcks = hold }
            strap.run()
            while hold, session.acknowledgeBurst() { strap.run() }
            XCTAssertEqual(events.last, .complete(records: 0))
            XCTAssertEqual(strap.log.filter { $0.command == 0x16 }.count, 2)
            XCTAssertEqual(strap.mark, 9001)
        }
    }

    /// In the middle of a download it changes neither the progress nor the
    /// place to go back to.
    func testABurstThatNamesNoPlaceLeavesTheProgressAlone() throws {
        let strap = FakeStrap(mark: 9001, pages: 8)
        var fractions: [Double] = []
        let session = sync(strap) { session in
            let report = session.onEvent
            session.onEvent = { event in
                report?(event)
                guard event == .burstEnd, let progress = session.progress else { return }
                fractions.append(progress.fraction)
                if fractions.count == 3 { strap.placeless = 1 }
            }
        }
        strap.run()
        XCTAssertEqual(fractions, [0.125, 0.25, 0.375, 0.375, 0.5, 0.625, 0.75, 0.875, 1])
        XCTAssertEqual(session.recordCount, 24)
        XCTAssertTrue(session.isBookmarkBack)
    }

    func testReadsEverythingAndPutsTheBookmarkBack() {
        for empty in [false, true] {
            let strap = FakeStrap(mark: 5 * FakeStrap.ring - 3, pages: 8) // over the end of the ring
            strap.emptyAfterGoingBack = empty
            let start = strap.mark
            let session = sync(strap)
            strap.run()
            XCTAssertEqual(events.last, .complete(records: 24))
            XCTAssertTrue(session.isBookmarkBack)
            XCTAssertNil(session.owedBookmark)
            XCTAssertEqual(strap.mark, start)
            let first = times
            // The next app, an ordinary one, gets all of it and the newest page.
            let next = sync(strap, keep: false)
            strap.run()
            XCTAssertTrue(next.finished)
            XCTAssertEqual(Array(times.prefix(first.count)), first)
            XCTAssertEqual(strap.mark, strap.write + 1)
        }
    }

    func testAnOrdinarySyncNeverMovesTheBookmarkBack() {
        let strap = FakeStrap(mark: 100, pages: 5)
        let session = sync(strap, keep: false)
        strap.run()
        XCTAssertEqual(events.last, .complete(records: 18))
        XCTAssertFalse(session.isBookmarkBack)
        XCTAssertEqual(strap.mark, 106)
    }

    func testAStrapThatDoesNotGoBackIsTriedThreeTimesAndSaidSo() {
        let strap = FakeStrap(mark: 100, pages: 5)
        strap.goesBack = false
        let session = sync(strap)
        strap.run()
        XCTAssertEqual(events.last, .complete(records: 15))
        XCTAssertFalse(session.isBookmarkBack)
        XCTAssertEqual(session.owedBookmark, HistoryBookmark(page: 100, lap: 0))
        XCTAssertEqual(strap.log.filter { $0.params == HistoryBookmark(page: 100, lap: 0).ackParams }.count, 3)
    }

    func testAbortTheCapAndADamagedBurstPutItBack() {
        let capped = FakeStrap(mark: 100, pages: 9)
        _ = sync(capped) { $0.stopAfterRecords = 7 }
        capped.run()
        XCTAssertEqual(events.last, .complete(records: 9))
        XCTAssertEqual(capped.mark, 100)

        let damaged = FakeStrap(mark: 100, pages: 9)
        damaged.damagedPages = [103]
        let refused = sync(damaged)
        damaged.run()
        XCTAssertEqual(events.last, .burstDamaged)
        XCTAssertEqual(damaged.mark, 100)
        XCTAssertNotNil(refused.owedBookmark, "sent, but not confirmed")

        let aborted = FakeStrap(mark: 100, pages: 9)
        let session = sync(aborted) { session in
            let record = session.onEvent
            session.onEvent = { event in
                record?(event)
                if case .burstStart = event, session.recordCount == 6 { session.abort() }
            }
        }
        aborted.run()
        XCTAssertTrue(session.finished)
        XCTAssertEqual(aborted.mark, 100)
    }

    /// The clean way to stop early: decided in the middle of a burst, done at
    /// its end, where the strap takes its old bookmark back.
    func testACapSetInTheMiddleOfABurstStopsCleanly() {
        for (after, total) in [(1, 3), (7, 9)] {
            let strap = FakeStrap(mark: 100, pages: 9)
            let session = sync(strap) { session in
                let record = session.onEvent
                session.onEvent = { event in
                    record?(event)
                    if case .record = event, session.recordCount == after { session.stopAfterRecords = 0 }
                }
            }
            strap.run()
            XCTAssertEqual(events.last, .complete(records: total))
            XCTAssertTrue(session.isBookmarkBack)
            XCTAssertNil(session.owedBookmark)
            XCTAssertEqual(strap.mark, 100)
        }
    }

    /// Seen on an MG, 2026-12-30: in the middle of a burst the strap did not
    /// go back. The next complete download put it right.
    func testAnAbortTheStrapIgnoresIsPutRightByTheNextSession() {
        let strap = FakeStrap(mark: 100, pages: 9)
        strap.goesBack = false
        let first = sync(strap) { session in
            let record = session.onEvent
            session.onEvent = { event in
                record?(event)
                if case .record = event, session.recordCount == 7 { session.abort() }
            }
        }
        strap.run()
        XCTAssertTrue(first.finished)
        XCTAssertFalse(first.isBookmarkBack)
        XCTAssertEqual(first.owedBookmark, HistoryBookmark(page: 100, lap: 0))
        XCTAssertEqual(strap.mark, 102)

        strap.goesBack = true
        let next = sync(strap, inherit: first.owedBookmark)
        strap.run()
        XCTAssertEqual(times.first, 102 * 14, "goes on where it was")
        XCTAssertTrue(next.isBookmarkBack)
        XCTAssertEqual(strap.mark, 100)
    }

    func testHeldAcksAreKeptToo() {
        let strap = FakeStrap(mark: 100, pages: 2)
        let session = sync(strap) { $0.holdAcks = true }
        strap.run()
        XCTAssertTrue(session.hasPendingAck)
        XCTAssertTrue(session.acknowledgeBurst())
        strap.run()
        XCTAssertEqual(strap.mark, 101)
        XCTAssertTrue(session.acknowledgeBurst(), "the last one, sent as the old bookmark")
        XCTAssertFalse(session.finished, "waits for the strap to confirm")
        strap.run()
        XCTAssertEqual(events.last, .complete(records: 6))
        XCTAssertEqual(strap.mark, 100)
    }

    func testADroppedLinkIsPutRightByTheNextSession() {
        let strap = FakeStrap(mark: 100, pages: 9)
        let first = sync(strap) { session in
            let record = session.onEvent
            session.onEvent = { event in
                record?(event)
                if case .burstStart = event, session.recordCount == 12 { strap.linkUp = false }
            }
        }
        strap.run()
        first.endForLostLink()
        XCTAssertEqual(events.last, .linkDropped)
        XCTAssertEqual(first.owedBookmark, HistoryBookmark(page: 100, lap: 0))
        XCTAssertEqual(strap.mark, 104)

        strap.linkUp = true
        let next = sync(strap, inherit: first.owedBookmark)
        strap.run()
        XCTAssertEqual(times.first, 104 * 14, "goes on where it was")
        XCTAssertTrue(next.isBookmarkBack)
        XCTAssertEqual(strap.mark, 100)
    }

    /// Ahead of the strap's own bookmark it would free unread records, and
    /// from a ring round ago it names other records.
    func testABookmarkTheStrapCanNotGoBackToIsIgnored() {
        for wrong: Int64 in [FakeStrap.ring * 2 + 105, FakeStrap.ring + 104, FakeStrap.ring] {
            let strap = FakeStrap(mark: FakeStrap.ring * 2 + 100, pages: 4)
            let session = sync(strap) { $0.bookmark = strap.bookmark(wrong) }
            strap.run()
            XCTAssertEqual(session.bookmark, HistoryBookmark(page: 100, lap: 2))
            XCTAssertEqual(strap.mark, FakeStrap.ring * 2 + 100)
        }
    }

    func testWithoutTheStrapsReplyNothingIsAcked() {
        let strap = FakeStrap(mark: 100, pages: 4)
        let session = HistorySync(send: { command, params in if command != 0x22 { strap.receive(command, params) } })
        strap.session = session
        session.keepsRecords = true
        session.onEvent = { [unowned self] in events.append($0) }
        session.start()
        strap.run()
        XCTAssertEqual(events.last, .stalled)
        XCTAssertFalse(strap.log.contains { $0.command == 0x17 })
    }

    func testAStrapThatStaysSilentAtTheEndStillEndsTheSession() {
        let strap = FakeStrap(mark: 100, pages: 3)
        strap.silentAfterGoingBack = true
        let time = Clock()
        var watch = SilenceWatch()
        watch.now = { time.now }
        watch.after = { _, action in time.checks.append(action) }
        let session = HistorySync(send: { strap.receive($0, $1) }, watch: watch)
        strap.session = session
        session.keepsRecords = true
        session.onEvent = { [unowned self] in events.append($0) }
        session.start()
        strap.run()
        XCTAssertFalse(session.finished)
        for _ in 0..<10 where !session.finished { time.tick(watch) }
        XCTAssertEqual(events.last, .complete(records: 9))
        XCTAssertFalse(session.isBookmarkBack)
        XCTAssertNotNil(session.owedBookmark)
    }

    func testProgressFollowsThePages() {
        let strap = FakeStrap(mark: 100, pages: 4)
        var seen: [HistoryProgress] = []
        let session = sync(strap, keep: false) { session in
            session.onEvent = { event in
                if event == .burstEnd, let progress = session.progress { seen.append(progress) }
            }
        }
        XCTAssertNil(session.progress)
        strap.run()
        XCTAssertEqual(seen.map(\.fraction), [0.25, 0.5, 0.75, 1, 1])
        XCTAssertEqual(seen.map(\.historyLeft), [54, 40, 26, 0, 0])
    }

    /// A reply from our own MG, 2026-12-14, checked against the download that
    /// followed: its first record is of the second at 62.
    func testTheRangeOfARealReply() throws {
        var body = [UInt8](repeating: 0, count: 67)
        func put(_ value: UInt32, _ at: Int) { for i in 0..<4 { body[at + i] = UInt8(truncatingIfNeeded: value >> (8 * i)) } }
        body[0] = 1
        for (value, at) in [(30_719, 5), (30_757, 9), (30_719, 13), (10, 17), (131_072, 21), (38, 25), (1_797_248_660, 49), (1_797_256_783, 57)] as [(UInt32, Int)] { put(value, at) }
        let range = try XCTUnwrap(HistoryRange(frame: makeTestFrame(payload: [0x24, 0, 0x22, 0, 1] + body)))
        XCTAssertEqual(range.bookmark, HistoryBookmark(page: 30_719, lap: 10))
        XCTAssertEqual(range.pagesWaiting, 38)
        XCTAssertEqual(range.oldest, Date(timeIntervalSince1970: 1_797_248_660))
        XCTAssertEqual(range.newest, Date(timeIntervalSince1970: 1_797_256_783))
        XCTAssertNil(HistoryRange(frame: makeTestFrame(payload: [0x24, 0, 0x22, 0, 2, 0, 0, 0])), "the pending reply")
        XCTAssertNil(HistoryRange(frame: makeTestFrame(payload: [0x24, 0, 0x22, 0, 1] + body.prefix(56))))
    }

    /// The owed bookmark lives on the strap object, for that strap only.
    func testTheStrapRemembersWhatIsOwed() {
        let strap = Strap()
        strap.owedBookmark = HistoryBookmark(page: 7, lap: 1)
        let session = strap.syncHistory()
        XCTAssertEqual(session.inheritedBookmark, HistoryBookmark(page: 7, lap: 1))
        session.abort()
        XCTAssertEqual(strap.owedBookmark, HistoryBookmark(page: 7, lap: 1), "no reply, so still owed")
        strap.connect(to: "00000000-0000-0000-0000-00000000000B")
        XCTAssertNil(strap.owedBookmark)
        strap.disconnect()
    }

    /// Runs `action` in the START after `records` records.
    private func at(_ records: Int, of session: HistorySync, _ action: @escaping () -> Void) {
        let record = session.onEvent
        session.onEvent = { event in
            record?(event)
            if case .burstStart = event, session.recordCount == records { action() }
        }
    }

    func testABookmarkSetLateIsCheckedToo() {
        for wrong in [HistoryBookmark(page: 115, lap: 0), nil] {
            let strap = FakeStrap(mark: 100, pages: 20)
            let session = sync(strap) { session in
                session.stopAfterRecords = 6
                at(0, of: session) { session.bookmark = wrong }
            }
            strap.run()
            XCTAssertEqual(session.bookmark, HistoryBookmark(page: 100, lap: 0))
            XCTAssertEqual(strap.mark, 100)
        }
    }

    func testKeepingDecidedLateStillKnowsWhatIsOwed() {
        let owed = HistoryBookmark(page: 100, lap: 0)
        let strap = FakeStrap(mark: 104, pages: 5)
        _ = sync(strap, keep: false, inherit: owed) { session in
            session.bookmark = HistoryBookmark(page: 900, lap: 0) // no use, so the owed one counts
            at(3, of: session) { session.keepsRecords = true }
        }
        strap.run()
        XCTAssertEqual(strap.mark, 100)
    }

    func testAnAbortWhileTheDownloadIsReopenedPutsItBack() {
        let strap = FakeStrap(mark: 100, pages: 5)
        strap.completeAt = 101
        let session = sync(strap) { session in
            session.holdAcks = true
        }
        strap.run()
        session.acknowledgeBurst()
        strap.run()
        XCTAssertTrue(session.acknowledgeBurst(), "COMPLETE came while it was held")
        session.abort()
        XCTAssertEqual(strap.log.suffix(3).map(\.command), [0x16, 0x17, 0x14])
        strap.run()
        XCTAssertEqual(strap.mark, 100)
    }

    /// Headless: what would be written is in the log, in order.
    func testOtherCommandsPutTheBookmarkBackBeforeTheyStopTheDownload() throws {
        for stop in [{ $0.abortHistoricalTransmits() }, { $0.armRawStream() }] as [(Strap) -> UInt8?] {
            let strap = Strap()
            let fake = FakeStrap(mark: 100, pages: 9)
            let session = strap.syncHistory()
            session.keepsRecords = true
            fake.session = session
            for command: UInt8 in [0x22, 0x16] { fake.receive(command, [0x00]) }
            fake.run()
            XCTAssertEqual(session.recordCount, 3)
            var logs: [String] = []
            strap.onLog = { logs.append($0) }
            _ = stop(strap)
            let ack = try XCTUnwrap(logs.firstIndex { $0.contains("0x17") }, "\(logs)")
            let abort = try XCTUnwrap(logs.firstIndex { $0.contains("0x14") }, "\(logs)")
            XCTAssertLessThan(ack, abort)
            XCTAssertEqual(logs.filter { $0.contains("0x17") }.count, 1)
            XCTAssertEqual(strap.owedBookmark, HistoryBookmark(page: 100, lap: 0))
            // An ordinary session that acks nothing leaves the debt standing.
            let ordinary = strap.syncHistory()
            ordinary.take(fake.rangeFrame())
            ordinary.abort()
            XCTAssertNotNil(strap.owedBookmark)
        }
    }

    func testTwoBadBurstsDoNotBlockTheHistory() {
        let strap = FakeStrap(mark: 100, pages: 6)
        strap.damagedPages = [101, 103]
        var refused: Set<[UInt8]> = []
        var ends: [HistorySync.Event?] = []
        for _ in 0..<3 {
            _ = sync(strap) { session in
                session.toleratedBursts = refused
                session.onRefusal = { refused.insert($0) }
            }
            strap.run()
            ends.append(events.last)
        }
        XCTAssertEqual(ends, [.burstDamaged, .burstDamaged, .complete(records: 18)])
        XCTAssertEqual(strap.mark, 100)
    }

    func testTheStrapForgetsARefusedBurstOnlyWhenItsRecordsAreFreed() {
        for keep in [true, false] {
            let strap = Strap()
            let fake = FakeStrap(mark: 100, pages: 9)
            let bad = fake.bookmark(101).ackParams
            strap.refusedBursts = [bad]
            let session = strap.syncHistory()
            session.keepsRecords = keep
            fake.session = session
            for command: UInt8 in [0x22, 0x16] { fake.receive(command, [0x00]) }
            fake.run()
            XCTAssertTrue(session.hasAcked)
            XCTAssertEqual(strap.refusedBursts, keep ? [bad] : [])
        }
    }

    /// Seen on an MG and a 5.0: a download asked for right after an interrupted
    /// burst brought only that burst's END. The strap gets its own bookmark as
    /// the ack, never the END's: that would free records nobody has.
    func testAnEndWithoutItsBurstIsAnsweredWithTheStrapsOwnBookmarkOnce() {
        for (known, keep) in [(true, false), (true, true), (false, false)] {
            let time = Clock()
            var watch = SilenceWatch()
            watch.now = { time.now }
            watch.after = { _, action in time.checks.append(action) }
            var sent: [UInt8] = []
            var acks: [[UInt8]] = []
            let session = HistorySync(send: { command, params in
                sent.append(command)
                if command == 0x17 { acks.append(params) }
            }, watch: watch)
            events = []
            session.onEvent = { [unowned self] in events.append($0) }
            session.keepsRecords = keep
            session.start()
            let strap = FakeStrap(mark: 5305, pages: 9)
            if known { session.take(strap.rangeFrame()) }
            let place = strap.bookmark(5306).ackParams.dropFirst()
            let end = makeTestFrame(payload: [0x31, 0, 2] + [UInt8](repeating: 0, count: 10) + place + [0, 0, 0, 0])
            session.take(end)
            XCTAssertEqual(sent, [0x14, 0x22, 0x16])
            time.tick(watch)
            let again: [UInt8] = known ? [0x17, 0x14, 0x16] : [0x14, 0x16]
            XCTAssertEqual(sent, [0x14, 0x22, 0x16] + again)
            session.take(end) // it repeats itself
            for _ in 0..<10 where !session.finished { time.tick(watch) }
            XCTAssertEqual(sent, [0x14, 0x22, 0x16] + again + [0x14])
            XCTAssertEqual(acks, known ? [strap.bookmark(5305).ackParams] : [])
            XCTAssertFalse(session.hasAcked, "nothing was freed")
            XCTAssertNil(session.owedBookmark)
            XCTAssertEqual(events, [.stalled])
        }
    }
}
