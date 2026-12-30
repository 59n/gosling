import XCTest
@testable import Gosling

/// The offload session, driven frame by frame without a strap: the ritual
/// bytes out, every event in order, the ack walking the bursts, and the three
/// ways a session ends (complete, abort, dropped link).
@MainActor
final class HistorySyncTests: XCTestCase {
    /// Builds a strap->app push frame with correct CRCs, the way the strap
    /// sends it (same helper shape as HistoryTests/DataPacketTests).
    private func makeFrame(payload: [UInt8]) -> Frame {
        var padded = payload
        let pad = (4 - payload.count % 4) % 4
        padded += repeatElement(0x00, count: pad)
        var bytes: [UInt8] = [0xAA, 0x01]
        func le16(_ v: UInt16) -> [UInt8] { [UInt8(v & 0xFF), UInt8(v >> 8)] }
        bytes += le16(UInt16(padded.count + 4))
        bytes += le16(0x0001)                             // routing strap -> app
        bytes += le16(Frame.crc16Modbus(Array(bytes[0...5])))
        bytes += padded
        let crc = Frame.crc32(padded)
        bytes += le16(UInt16(crc & 0xFFFF))
        bytes += le16(UInt16(crc >> 16))
        return Frame(bytes)!
    }

    /// A HISTORY_END carrying sector 0x1c:0x10, offset 0x21:0x00.
    private func endFrame() -> Frame {
        makeFrame(payload: [0x31, 0x07, 0x02,
                            0x06, 0x1d, 0x6b, 0x47,
                            0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0xFF,
                            0x1c, 0x10, 0x00, 0x00,
                            0x21, 0x00, 0x00, 0x00,
                            0x01, 0x02, 0x03])
    }

    /// One historical data record: the golden night record's values
    /// (HR 58, RR 1027/1008 ms), built by the shared test-bytes helper.
    private func recordFrame() -> Frame {
        makeFrame(payload: HistoricalTestBytes.payload())
    }

    /// A session plus a recorder of every write the strap would receive.
    /// The log is a class so the test sees appends made after makeSession
    /// returns (a value-type array would be snapshotted, empty, at return).
    private final class SentLog {
        var entries: [(command: UInt8, params: [UInt8])] = []
    }

    private func makeSession(time: FakeTime? = nil) -> (HistorySync, SentLog) {
        let log = SentLog()
        var watch = SilenceWatch()
        if let time {
            watch.now = { time.now }
            watch.after = { time.plan(after: $0, $1) }
        }
        let session = HistorySync(send: { command, params in
            log.entries.append((command, params))
        }, watch: watch)
        return (session, log)
    }

    /// A clock that only moves when a test moves it.
    @MainActor private final class FakeTime {
        private(set) var now: TimeInterval = 1_000
        private var planned: [(due: TimeInterval, action: @MainActor () -> Void)] = []

        func plan(after delay: TimeInterval, _ action: @escaping @MainActor () -> Void) {
            planned.append((now + delay, action))
        }

        /// Lets time pass with every timer firing when it is due.
        func pass(_ seconds: TimeInterval) {
            let end = now + seconds
            while let next = planned.indices.min(by: { planned[$0].due < planned[$1].due }),
                  planned[next].due <= end {
                let timer = planned.remove(at: next)
                now = max(now, timer.due)
                timer.action()
            }
            now = end
        }

        /// The process sleeps: the timers that came due fire afterwards.
        func sleep(_ seconds: TimeInterval) {
            now += seconds
            let late = planned.filter { $0.due <= now }
            planned.removeAll { $0.due <= now }
            for timer in late { timer.action() }
        }
    }

    func testStartSendsTheThreeStepRitual() {
        let (session, log) = makeSession()
        session.start()
        XCTAssertEqual(log.entries.map(\.command), [0x14, 0x22, 0x16],
                       "abort leftover, query range, trigger the offload")
        XCTAssertEqual(log.entries[2].params, [0x00],
                       "the trigger's [0x00] payload is load-bearing (empty serves zero records)")
        XCTAssertEqual(session.finished, false)
        XCTAssertEqual(session.recordCount, 0)
    }

    func testFullSessionEventsInOrder() {
        let (session, log) = makeSession()
        session.start()
        var events: [HistorySync.Event] = []
        session.onEvent = { events.append($0) }

        session.take(makeFrame(payload: [0x31, 0x06, 0x01, 0x06, 0x1d, 0x6b, 0x47]))
        session.take(recordFrame())
        session.take(recordFrame())
        session.take(endFrame())
        session.take(makeFrame(payload: [0x31, 0x08, 0x03, 0x06, 0x1d, 0x6b, 0x47]))

        XCTAssertEqual(events.count, 5)
        guard case .burstStart = events[0] else { XCTFail("expected burstStart"); return }
        guard case .record(let first) = events[1] else { XCTFail("expected record"); return }
        XCTAssertEqual(first.heartRate, 58, "the record parses on its way through the session")
        guard case .record = events[2] else { XCTFail("expected second record"); return }
        guard case .burstEnd = events[3] else { XCTFail("expected burstEnd"); return }
        guard case .complete(let n) = events[4] else { XCTFail("expected complete"); return }
        XCTAssertEqual(n, 2, "complete reports the session's record tally")
        XCTAssertEqual(session.recordCount, 2)
        XCTAssertEqual(session.finished, true)

        // The END's ack went out as 0x17 with the raw sector:offset bytes.
        let acks = log.entries.filter { $0.command == 0x17 }
        XCTAssertEqual(acks.count, 1)
        XCTAssertEqual(acks[0].params, [0x01, 0x1c, 0x10, 0x00, 0x00, 0x21, 0x00, 0x00, 0x00])
    }

    func testFinishedSessionIgnoresLateFrames() {
        let (session, log) = makeSession()
        session.start()
        session.take(makeFrame(payload: [0x31, 0x08, 0x03, 0x06, 0x1d, 0x6b, 0x47]))
        let before = log.entries.count
        session.take(recordFrame())
        XCTAssertEqual(log.entries.count, before, "a finished session writes nothing more")
    }

    func testAbortStopsTheSessionAndKeepsRecords() {
        let (session, log) = makeSession()
        session.start()
        var dropped = false
        session.onEvent = { if case .linkDropped = $0 { dropped = true } }
        session.abort()
        XCTAssertEqual(session.finished, true)
        XCTAssertEqual(log.entries.last?.command, 0x14, "abort tells the strap to stop")
        session.take(recordFrame())
        XCTAssertEqual(session.recordCount, 0, "frames after the abort are ignored")
        XCTAssertEqual(dropped, false)
    }

    /// The cap ends the session at the end of the burst it is reached in,
    /// after the ack. Stopping in the middle would leave the burst un-acked,
    /// and a cap below the burst size would then never get anywhere.
    func testStopAfterRecordsFinishesAndAcksTheBurst() {
        let (session, log) = makeSession()
        session.start()
        session.stopAfterRecords = 2
        var events: [HistorySync.Event] = []
        session.onEvent = { events.append($0) }

        session.take(startFrame())
        for _ in 0..<3 { session.take(recordFrame()) }
        XCTAssertFalse(session.finished, "the cap does not cut the burst off")
        XCTAssertEqual(log.entries.count, 3)
        session.take(endFrame())

        XCTAssertTrue(session.finished)
        XCTAssertEqual(log.entries.map(\.command), [0x14, 0x22, 0x16, 0x17, 0x14],
                       "the burst is acked, then the download is stopped")
        XCTAssertEqual(session.recordCount, 3, "past the cap, by less than one burst")
        XCTAssertEqual(Array(events.suffix(2)), [.burstEnd, .complete(records: 3)])

        session.take(recordFrame())                     // late frames ignored
        XCTAssertEqual(session.recordCount, 3)
    }

    func testCapNotReachedAtABurstEndGoesOn() {
        let (session, log) = makeSession()
        session.start()
        session.stopAfterRecords = 2
        session.take(startFrame())
        session.take(recordFrame())
        session.take(endFrame())
        XCTAssertFalse(session.finished)
        XCTAssertEqual(log.entries.last?.command, 0x17)
    }

    func testNoCapDrainsEverything() {
        let (session, _) = makeSession()
        session.start()
        session.take(startFrame())
        var events: [HistorySync.Event] = []
        session.onEvent = { events.append($0) }
        for _ in 0..<5 { session.take(recordFrame()) }
        session.take(endFrame())
        XCTAssertFalse(session.finished, "without stopAfterRecords the END, not a cap, finishes it")
        session.take(makeFrame(payload: [0x31, 0x08, 0x03, 0x06, 0x1d, 0x6b, 0x47]))
        guard case .complete = events.last else { XCTFail("expected complete from the END"); return }
    }

    func testLinkDropEndsTheSession() {
        let (session, _) = makeSession()
        session.start()
        var events: [HistorySync.Event] = []
        session.onEvent = { events.append($0) }
        session.endForLostLink()
        XCTAssertEqual(events.count, 1)
        guard case .linkDropped = events[0] else { XCTFail("expected linkDropped"); return }
        XCTAssertEqual(session.finished, true)
    }

    // MARK: holdAcks: the app acks only after it saved the burst

    private let expectedAck: [UInt8] = [0x01, 0x1c, 0x10, 0x00, 0x00, 0x21, 0x00, 0x00, 0x00]

    func testHoldAcksWaitsForTheApp() {
        let (session, log) = makeSession()
        session.holdAcks = true
        session.start()
        session.take(startFrame())
        var events: [HistorySync.Event] = []
        session.onEvent = { events.append($0) }
        session.take(recordFrame())
        session.take(endFrame())
        XCTAssertEqual(log.entries.count, 3, "no ack before the app confirms")
        XCTAssertTrue(session.hasPendingAck)
        guard case .burstEnd? = events.last else { XCTFail("expected burstEnd"); return }

        XCTAssertTrue(session.acknowledgeBurst())
        XCTAssertEqual(log.entries.count, 4)
        XCTAssertEqual(log.entries[3].command, 0x17)
        XCTAssertEqual(log.entries[3].params, expectedAck)
        XCTAssertFalse(session.hasPendingAck)
        XCTAssertFalse(session.acknowledgeBurst(), "a second call sends nothing")
        XCTAssertEqual(log.entries.count, 4)
    }

    func testDefaultAcksAtOnceAndHasNothingToAcknowledge() {
        let (session, log) = makeSession()
        session.start()
        session.take(startFrame())
        session.take(endFrame())
        XCTAssertEqual(log.entries.last?.command, 0x17)
        XCTAssertEqual(log.entries.last?.params, expectedAck)
        XCTAssertFalse(session.hasPendingAck)
        XCTAssertFalse(session.acknowledgeBurst())
        XCTAssertEqual(log.entries.count, 4)
    }

    func testHeldAckIsDroppedOnAbort() {
        let (session, log) = makeSession()
        session.holdAcks = true
        session.start()
        session.take(startFrame())
        session.take(endFrame())
        session.abort()
        XCTAssertFalse(session.hasPendingAck)
        XCTAssertFalse(session.acknowledgeBurst(), "no ack after an abort")
        XCTAssertFalse(log.entries.contains { $0.command == 0x17 })
    }

    func testHeldAckIsDroppedOnLinkDrop() {
        let (session, log) = makeSession()
        session.holdAcks = true
        session.start()
        session.take(startFrame())
        session.take(endFrame())
        session.endForLostLink()
        XCTAssertFalse(session.acknowledgeBurst(), "no ack on a link that is gone")
        XCTAssertFalse(log.entries.contains { $0.command == 0x17 })
    }

    /// With holdAcks the cap waits for the app's ack.
    func testCapWaitsForTheHeldAck() {
        let (session, log) = makeSession()
        session.holdAcks = true
        session.stopAfterRecords = 1
        session.start()
        var events: [HistorySync.Event] = []
        session.onEvent = { events.append($0) }
        session.take(startFrame())
        session.take(recordFrame())
        session.take(endFrame())
        XCTAssertFalse(session.finished, "the app has not saved the burst yet")
        XCTAssertTrue(session.hasPendingAck)

        XCTAssertTrue(session.acknowledgeBurst())
        XCTAssertEqual(log.entries.map(\.command), [0x14, 0x22, 0x16, 0x17, 0x14])
        XCTAssertTrue(session.finished)
        XCTAssertEqual(events.last, .complete(records: 1))
    }

    // MARK: unparsed records: never dropped silently

    /// A 0x2F frame whose record type Gosling does not know (marker byte
    /// 0x14 here): the raw frame arrives as ``HistorySync/Event/unparsedRecord(_:)``,
    /// counted separately from ``HistorySync/recordCount``, and the burst
    /// still acks as before so the strap frees the record like any other.
    func testUnknownRecordTypeIsHandedOverNotDropped() {
        let (session, log) = makeSession()
        session.start()
        session.take(startFrame())
        var events: [HistorySync.Event] = []
        session.onEvent = { events.append($0) }

        // Type 0x2F, marker 0x14: none of 0x12/0x1a/0x11/0x16/0x10, so the
        // data-packet parse fails and the session must still report it.
        session.take(makeFrame(payload: [0x2F, 0x14, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00]))
        session.take(endFrame())

        XCTAssertEqual(session.unparsedRecordCount, 1)
        XCTAssertEqual(session.recordCount, 0, "an unparsed record is not a parsed record")
        guard case .unparsedRecord(let frame)? = events.first else {
            XCTFail("expected unparsedRecord"); return
        }
        XCTAssertEqual(frame.raw[8], 0x2F)
        XCTAssertEqual(frame.raw[9], 0x14, "the raw frame is handed over as-is")
        // The burst end still acks: the strap frees the record either way.
        let acks = log.entries.filter { $0.command == 0x17 }
        XCTAssertEqual(acks.count, 1)
        XCTAssertEqual(acks[0].params, expectedAck)
    }

    // MARK: giveWay: a newer session replaces this one

    func testGiveWayReportsSupersededOnceAndSendsNothing() {
        let (session, log) = makeSession()
        session.start()
        var events: [HistorySync.Event] = []
        session.onEvent = { events.append($0) }
        let afterStart = log.entries.count

        session.giveWay()
        XCTAssertTrue(session.finished)
        XCTAssertEqual(events.count, 1)
        guard case .superseded = events[0] else { XCTFail("expected superseded"); return }
        XCTAssertEqual(log.entries.count, afterStart, "giveWay sends no command: the new session's start() aborts first")

        session.giveWay()                                 // a finished session ignores it
        XCTAssertEqual(events.count, 1, "superseded fires exactly once")
        session.take(recordFrame())                    // late frames ignored
        XCTAssertEqual(session.recordCount, 0)
        XCTAssertEqual(session.unparsedRecordCount, 0)
    }

    func testGiveWayDropsTheHeldAck() {
        let (session, log) = makeSession()
        session.holdAcks = true
        session.start()
        session.take(startFrame())
        session.take(endFrame())
        XCTAssertTrue(session.hasPendingAck)

        session.giveWay()
        XCTAssertFalse(session.hasPendingAck)
        XCTAssertFalse(session.acknowledgeBurst(), "no ack after the session was superseded")
        XCTAssertFalse(log.entries.contains { $0.command == 0x17 }, "the held ack never goes out")
    }

    // MARK: damaged bursts: the refused ack keeps the records on the strap

    /// A history START event, the way the strap sends it.
    private func startFrame() -> Frame {
        makeFrame(payload: [0x31, 0x06, 0x01, 0x06, 0x1d, 0x6b, 0x47])
    }

    /// A well-formed frame damaged on the wire: one payload byte flipped,
    /// so the CRC32 fails and Frame(bytes) returns nil.
    private func damagedFrameBytes() -> [UInt8] {
        var raw = makeFrame(payload: [0x2F, 0x12, 0x00, 0x00, 0x00, 0x00]).raw
        raw[12] ^= 0xFF
        XCTAssertNil(Frame(raw), "the damaged bytes must fail the frame parse")
        return raw
    }

    /// A burst with a damaged frame in it is never acked: no 0x17 goes out,
    /// the session ends with the abort (0x14), and burstDamaged replaces
    /// burstEnd. The un-acked records stay on the strap, so the next session
    /// receives the burst again.
    func testDamagedBurstIsRefusedNotAcked() {
        let (session, log) = makeSession()
        session.start()
        var events: [HistorySync.Event] = []
        session.onEvent = { events.append($0) }
        let damaged = damagedFrameBytes()

        session.take(startFrame())
        session.take(recordFrame())
        session.takeDamage(damaged)
        session.take(endFrame())

        XCTAssertFalse(log.entries.contains { $0.command == 0x17 },
                       "a damaged burst is never acked")
        XCTAssertEqual(log.entries.last?.command, 0x14, "the session ends with the abort")
        XCTAssertTrue(session.finished)
        XCTAssertFalse(session.hasPendingAck)
        XCTAssertEqual(session.recordCount, 1, "the intact record was still handed over")
        XCTAssertTrue(events.contains(.damagedFrame(damaged)),
                      "the damaged bytes are handed over as they arrive")
        XCTAssertEqual(events.last, .burstDamaged, "burstDamaged replaces burstEnd")
    }

    /// The same burst damaged twice is treated normally: its bytes were
    /// already handed over as damagedFrame, so refusing the ack again would
    /// block the sync for ever. The first session hands the refused params
    /// over; the session carrying them acks the burst.
    func testSameBurstDamagedTwiceIsAcked() throws {
        let (first, firstLog) = makeSession()
        first.start()
        var refused: [UInt8]?
        first.onRefusal = { refused = $0 }
        let damaged = damagedFrameBytes()
        first.take(startFrame())
        first.takeDamage(damaged)
        first.take(endFrame())
        XCTAssertTrue(first.finished)
        XCTAssertFalse(firstLog.entries.contains { $0.command == 0x17 })
        XCTAssertEqual(refused, expectedAck, "the refused params go to Strap")

        let (second, secondLog) = makeSession()
        second.toleratedBursts = [try XCTUnwrap(refused)]
        second.start()
        var events: [HistorySync.Event] = []
        second.onEvent = { events.append($0) }
        second.take(startFrame())
        second.takeDamage(damaged)
        second.take(endFrame())

        XCTAssertEqual(secondLog.entries.filter { $0.command == 0x17 }.first?.params, expectedAck)
        XCTAssertTrue(events.contains(.burstEnd))
        XCTAssertFalse(events.contains(.burstDamaged))
        XCTAssertFalse(second.finished, "the session carries on: the burst was acked")
    }

    /// A clean resend of the refused burst acks as normal: the remembered
    /// params must not distort an undamaged burst.
    func testCleanResendOfTheRefusedBurstIsAcked() {
        let (session, log) = makeSession()
        session.toleratedBursts = [expectedAck]
        session.start()
        var events: [HistorySync.Event] = []
        session.onEvent = { events.append($0) }

        session.take(startFrame())
        session.take(recordFrame())
        session.take(endFrame())

        XCTAssertEqual(log.entries.filter { $0.command == 0x17 }.first?.params, expectedAck)
        XCTAssertTrue(events.contains(.burstEnd))
        XCTAssertFalse(session.finished)
    }

    /// Damage before the first START may have held that START up.
    func testDamageBeforeTheFirstStartRefusesTheFirstBurst() {
        let (session, log) = makeSession()
        session.start()
        var refused: [[UInt8]] = []
        session.onRefusal = { refused.append($0) }
        var events: [HistorySync.Event] = []
        session.onEvent = { events.append($0) }

        session.takeDamage(damagedFrameBytes())
        XCTAssertEqual(events, [], "left over, so not reported")

        session.take(startFrame())
        session.take(endFrame())
        XCTAssertFalse(log.entries.contains { $0.command == 0x17 }, "the START may have come late")
        XCTAssertEqual(events, [.burstStart, .burstDamaged])
        XCTAssertEqual(refused, [], "nothing was handed over, so the burst is not tolerated next time")
    }

    /// With holdAcks a damaged burst is refused without holding an ack: no
    /// pendingAck, and acknowledgeBurst() has nothing to send.
    func testHoldAcksRefusesTheDamagedBurstWithoutHoldingAnAck() {
        let (session, log) = makeSession()
        session.holdAcks = true
        session.start()
        session.take(startFrame())
        session.takeDamage(damagedFrameBytes())
        session.take(endFrame())

        XCTAssertTrue(session.finished)
        XCTAssertFalse(session.hasPendingAck, "no ack, held or otherwise")
        XCTAssertFalse(session.acknowledgeBurst())
        XCTAssertFalse(log.entries.contains { $0.command == 0x17 })
    }

    /// With holdAcks the second damage of the same burst is treated
    /// normally: the ack is held for acknowledgeBurst().
    func testHoldAcksHoldsTheAckedSecondDamage() {
        let (session, log) = makeSession()
        session.holdAcks = true
        session.toleratedBursts = [expectedAck]
        session.start()
        session.take(startFrame())
        session.takeDamage(damagedFrameBytes())
        session.take(endFrame())

        XCTAssertTrue(session.hasPendingAck, "the second damage is treated normally: the ack is held")
        XCTAssertTrue(session.acknowledgeBurst())
        XCTAssertEqual(log.entries.last?.command, 0x17)
        XCTAssertEqual(log.entries.last?.params, expectedAck)
    }

    /// A second START does not wipe out a loss seen before it.
    func testDamageStaysOnRecordOverASecondStart() {
        let (session, log) = makeSession()
        session.start()
        session.take(startFrame())
        session.takeDamage(damagedFrameBytes())
        session.take(startFrame())          // may have been held up behind the damage
        session.take(endFrame())
        XCTAssertFalse(log.entries.contains { $0.command == 0x17 })
        XCTAssertTrue(session.finished)
    }

    func testDamageBeforeTheFirstStartIsNotCompleteHistory() {
        let (session, _) = makeSession()
        session.start()
        var events: [HistorySync.Event] = []
        session.onEvent = { events.append($0) }
        session.takeDamage(damagedFrameBytes())
        session.take(startFrame())
        session.take(completeFrame())
        XCTAssertEqual(events.last, .burstDamaged)
    }

    func testDamageAndDoubtTogetherAreRemembered() {
        let (session, _) = makeSession()
        var refused: [[UInt8]] = []
        session.onRefusal = { refused.append($0) }
        session.start()
        session.take(startFrame())
        session.takeDamage(damagedFrameBytes())
        session.takeDoubt()
        session.take(endFrame())
        XCTAssertEqual(refused, [expectedAck])
    }

    func testDoubtAtTheEndOfHistoryRefuses() {
        let (session, _) = makeSession()
        var events: [HistorySync.Event] = []
        session.onEvent = { events.append($0) }
        session.start()
        session.take(startFrame())
        session.takeDoubt()
        session.take(completeFrame())
        XCTAssertEqual(events.last, .burstDamaged)
    }

    /// Refused out of doubt only: never tolerated, because no bytes of it were
    /// handed over.
    func testDoubtIsNeverTolerated() {
        for _ in 0..<2 {
            let (session, log) = makeSession()
            session.toleratedBursts = [expectedAck]
            var refused: [[UInt8]] = []
            session.onRefusal = { refused.append($0) }
            session.start()
            session.take(startFrame())
            session.takeDoubt()
            session.take(endFrame())
            XCTAssertTrue(session.finished)
            XCTAssertFalse(log.entries.contains { $0.command == 0x17 })
            XCTAssertEqual(refused, [])
        }
    }

    // MARK: an END without its START

    private func completeFrame() -> Frame {
        makeFrame(payload: [0x31, 0x08, 0x03, 0x06, 0x1d, 0x6b, 0x47])
    }

    private func acks(_ log: SentLog) -> [[UInt8]] {
        log.entries.filter { $0.command == 0x17 }.map(\.params)
    }

    /// Records and an END still in flight from an earlier download: the
    /// session did not see the whole burst, so an ack would free records the
    /// app never got.
    func testLeftoverBurstBeforeTheFirstStartIsNotAcked() {
        let (session, log) = makeSession()
        session.start()
        var events: [HistorySync.Event] = []
        session.onEvent = { events.append($0) }

        session.take(recordFrame())
        session.take(endFrame())
        XCTAssertEqual(acks(log), [])
        XCTAssertEqual(events, [], "its records come again in a burst of their own")
        XCTAssertEqual(session.recordCount, 0)
        XCTAssertFalse(session.finished)

        session.take(startFrame())
        session.take(recordFrame())
        session.take(endFrame())
        XCTAssertEqual(acks(log), [expectedAck], "the session's own burst is acked")
        XCTAssertEqual(session.recordCount, 1)
    }

    /// After a first burst a missing START can only have been lost.
    func testLostStartRefusesTheBurst() {
        let (session, log) = makeSession()
        session.start()
        session.take(startFrame())
        session.take(endFrame())
        XCTAssertEqual(acks(log).count, 1)

        var events: [HistorySync.Event] = []
        session.onEvent = { events.append($0) }
        var refused: [UInt8]?
        session.onRefusal = { refused = $0 }
        session.take(recordFrame())
        session.take(endFrame())

        XCTAssertEqual(acks(log).count, 1, "no second ack")
        XCTAssertEqual(log.entries.last?.command, 0x14)
        XCTAssertNil(refused, "no damaged bytes were handed over, so it is not tolerated next time")
        XCTAssertEqual(events.count, 2)
        XCTAssertEqual(events.last, .burstDamaged)
    }

    /// Damage between an END and the next START belongs to the next burst.
    func testDamageBetweenBurstsRefusesTheNextOne() {
        let (session, log) = makeSession()
        session.start()
        session.take(startFrame())
        session.take(endFrame())
        var events: [HistorySync.Event] = []
        session.onEvent = { events.append($0) }
        let damaged = damagedFrameBytes()

        session.takeDamage(damaged)
        session.take(startFrame())
        session.take(endFrame())

        XCTAssertEqual(events, [.damagedFrame(damaged), .burstStart, .burstDamaged])
        XCTAssertEqual(acks(log).count, 1)
    }

    /// An accepted damaged burst leaves no mark on the one after it.
    func testAcceptedDamageDoesNotCarryOver() {
        let (session, log) = makeSession()
        session.toleratedBursts = [expectedAck]
        session.start()
        session.take(startFrame())
        session.takeDamage(damagedFrameBytes())
        session.take(endFrame())
        session.toleratedBursts = []
        session.take(startFrame())
        session.take(endFrame())
        XCTAssertEqual(acks(log).count, 2)
        XCTAssertFalse(session.finished)
    }

    // MARK: END markers without a position

    /// 32 bytes: one short of the offset field. Read carelessly, the CRC32
    /// would end up in the ack.
    func testShortEndHasNoAckParamsAndIsNeverAcked() throws {
        let short = makeFrame(payload: [0x31, 0x07, 0x02, 0x06, 0x1d, 0x6b, 0x47,
                                        0, 0, 0, 0, 0, 0, 0x1c, 0x10, 0, 0, 0x21, 0, 0])
        XCTAssertEqual(short.raw.count, 32)
        let marker = try XCTUnwrap(short.historyEvent)
        XCTAssertEqual(marker.meta, .end)
        XCTAssertNil(marker.ackParams)

        let (session, log) = makeSession()
        session.start()
        var events: [HistorySync.Event] = []
        session.onEvent = { events.append($0) }
        session.take(startFrame())
        session.take(short)
        XCTAssertEqual(acks(log), [])
        XCTAssertEqual(events, [.burstStart, .burstDamaged])
        XCTAssertFalse(session.hasPendingAck)
    }

    // MARK: COMPLETE

    func testCompleteWaitsForTheHeldAck() {
        let (session, log) = makeSession()
        session.holdAcks = true
        session.start()
        session.take(startFrame())
        session.take(recordFrame())
        session.take(endFrame())
        session.take(completeFrame())
        XCTAssertFalse(session.finished, "the last burst can still be acked")
        XCTAssertTrue(session.acknowledgeBurst())
        XCTAssertTrue(session.finished)
        XCTAssertEqual(acks(log), [expectedAck])
        XCTAssertEqual(log.entries.last?.command, 0x17)
    }

    func testCompleteInsideADamagedBurstIsNotSuccess() {
        let (session, _) = makeSession()
        session.start()
        var events: [HistorySync.Event] = []
        session.onEvent = { events.append($0) }
        session.take(startFrame())
        session.takeDamage(damagedFrameBytes()) // the END, say
        session.take(completeFrame())
        XCTAssertEqual(events.last, .burstDamaged)
    }

    // MARK: calls from inside onEvent

    func testAbortFromBurstEndSendsNoAck() {
        let (session, log) = makeSession()
        session.start()
        var events: [HistorySync.Event] = []
        session.onEvent = { [unowned session] event in
            events.append(event)
            if event == .burstEnd { session.abort() }
        }
        session.take(startFrame())
        session.take(endFrame())
        XCTAssertEqual(acks(log), [])
        XCTAssertEqual(events, [.burstStart, .burstEnd])
    }

    func testAcknowledgeFromBurstEndAcksOnce() {
        for hold in [false, true] {
            let (session, log) = makeSession()
            session.holdAcks = hold
            session.stopAfterRecords = 0
            session.start()
            var events: [HistorySync.Event] = []
            session.onEvent = { [unowned session] event in
                events.append(event)
                if event == .burstEnd { XCTAssertTrue(session.acknowledgeBurst()) }
            }
            session.take(startFrame())
            session.take(endFrame())
            XCTAssertEqual(acks(log), [expectedAck])
            XCTAssertEqual(events, [.burstStart, .burstEnd, .complete(records: 0)], "one end only")
        }
    }

    func testAbortFromARecordIgnoresTheRestOfTheBurst() {
        let (session, log) = makeSession()
        session.start()
        session.onEvent = { [unowned session] event in
            if case .record = event { session.abort() }
        }
        session.take(startFrame())
        session.take(recordFrame())
        session.take(recordFrame())
        session.take(endFrame())
        XCTAssertEqual(session.recordCount, 1)
        XCTAssertEqual(acks(log), [])
    }

    // MARK: a strap that goes quiet

    func testSilenceEndsTheSessionAsStalled() {
        let time = FakeTime()
        let (session, log) = makeSession(time: time)
        session.start()
        var events: [HistorySync.Event] = []
        session.onEvent = { events.append($0) }

        time.pass(29)
        XCTAssertFalse(session.finished)
        time.pass(7)
        XCTAssertEqual(events, [.stalled])
        XCTAssertTrue(session.finished)
        XCTAssertEqual(log.entries.last?.command, 0x14)
        XCTAssertEqual(acks(log), [])

        time.pass(100)
        XCTAssertEqual(events.count, 1)
    }

    func testRecordsKeepTheSessionAliveAndOtherFramesDoNot() {
        let time = FakeTime()
        let (session, _) = makeSession(time: time)
        session.start()
        session.take(startFrame())
        for _ in 0..<10 {
            time.pass(20)
            session.take(recordFrame())
        }
        XCTAssertFalse(session.finished)
        for _ in 0..<4 {
            time.pass(10)
            session.take(makeFrame(payload: [0x30, 0, 0, 0, 0, 0, 0, 0]))
        }
        XCTAssertTrue(session.finished, "live events are not history")
    }

    func testAHeldAckIsNoStall() {
        let time = FakeTime()
        let (session, _) = makeSession(time: time)
        session.holdAcks = true
        session.start()
        session.take(startFrame())
        session.take(endFrame())
        time.pass(3_600)
        XCTAssertFalse(session.finished, "the strap waits for the app here")
        XCTAssertTrue(session.acknowledgeBurst())
        time.pass(29)
        XCTAssertFalse(session.finished, "the count starts at the ack")
        time.pass(7)
        XCTAssertTrue(session.finished)
    }

    func testSleepIsNoStall() {
        let time = FakeTime()
        let (session, _) = makeSession(time: time)
        session.start()
        session.take(startFrame())
        time.pass(27)
        time.sleep(3_600)
        XCTAssertFalse(session.finished, "history may be waiting to be delivered")
        session.take(recordFrame())
        time.pass(29)
        XCTAssertFalse(session.finished)
        time.pass(7)
        XCTAssertTrue(session.finished, "awake and quiet again")
    }

    /// Frames stuck in Strap's buffers are asked for before giving up.
    func testQuietHookCanBringTheSessionBack() {
        let time = FakeTime()
        let (session, _) = makeSession(time: time)
        session.start()
        var asked = 0
        session.onQuiet = { [unowned session] in
            asked += 1
            if asked == 1 { session.take(self.startFrame()) }
        }
        time.pass(33)
        XCTAssertGreaterThan(asked, 1)
        XCTAssertFalse(session.finished, "the START it brought counts")
    }

    /// A check that comes only a little late, by a short sleep or a busy
    /// app, is left out as well, and does not add to the count.
    func testALateCheckIsNotCountedAsSilence() {
        let time = FakeTime()
        let (session, _) = makeSession(time: time)
        session.start()
        time.pass(27)                       // five quiet checks, the next one decides
        time.sleep(5)                       // due after 3 s, comes 2 s late
        XCTAssertFalse(session.finished, "a late check says nothing about the strap")
        time.pass(4.9)
        XCTAssertFalse(session.finished)
        time.pass(0.2)
        XCTAssertTrue(session.finished, "the next one in time does")
    }

    func testDamagedBytesAreASignOfLife() {
        let time = FakeTime()
        let (session, _) = makeSession(time: time)
        session.start()
        session.take(startFrame())
        for _ in 0..<10 {
            time.pass(20)
            session.takeDamage(damagedFrameBytes())
        }
        XCTAssertFalse(session.finished, "bytes arrive, so the strap is not silent")
    }

    func testAnswersToTheRequestAreASignOfLife() {
        for (command, alive) in [(0x22, true), (0x16, true), (0x03, false)] as [(UInt8, Bool)] {
            let time = FakeTime()
            let (session, _) = makeSession(time: time)
            session.start()
            for _ in 0..<4 {
                time.pass(20)
                session.take(makeFrame(payload: [0x24, 0x01, command, 0x01, 0x02]))
            }
            XCTAssertEqual(session.finished, !alive, "command \(command)")
        }
    }

    // MARK: the same END again

    /// The strap missed the ack: the records are saved, so it is sent again.
    func testARepeatedEndIsAckedAgain() {
        let (session, log) = makeSession()
        session.start()
        var events: [HistorySync.Event] = []
        session.onEvent = { events.append($0) }
        session.take(startFrame())
        session.take(recordFrame())
        session.take(endFrame())
        session.take(endFrame())
        XCTAssertEqual(acks(log), [expectedAck, expectedAck])
        XCTAssertEqual(events.last, .burstEnd)
        XCTAssertEqual(events.count, 3, "the app hears of the burst once")
        XCTAssertFalse(session.finished)
    }

    func testARepeatedEndWhileTheAckIsHeldIsIgnored() {
        let (session, log) = makeSession()
        session.holdAcks = true
        session.start()
        session.take(startFrame())
        session.take(endFrame())
        session.take(endFrame())
        XCTAssertEqual(acks(log), [], "the app has not saved it yet")
        XCTAssertTrue(session.hasPendingAck)
        XCTAssertTrue(session.acknowledgeBurst())
        XCTAssertEqual(acks(log), [expectedAck])
    }

    func testARepeatedEndAfterALossIsRefused() {
        let (session, log) = makeSession()
        session.start()
        session.take(startFrame())
        session.take(endFrame())
        session.takeDamage(damagedFrameBytes())
        session.take(endFrame())
        XCTAssertEqual(acks(log).count, 1)
        XCTAssertTrue(session.finished)
    }

    func testAStrapThatOnlyRepeatsItsEndStalls() {
        let time = FakeTime()
        let (session, _) = makeSession(time: time)
        session.start()
        session.take(startFrame())
        session.take(endFrame())
        for _ in 0..<8 {
            time.pass(5)
            session.take(endFrame())
        }
        XCTAssertTrue(session.finished)
    }

    /// The app's ack for the first burst must not free the second.
    func testADifferentEndWhileAnAckIsHeldRefuses() {
        let (session, log) = makeSession()
        session.holdAcks = true
        session.start()
        var events: [HistorySync.Event] = []
        session.onEvent = { events.append($0) }
        session.take(startFrame())
        session.take(endFrame())
        session.take(startFrame())
        session.take(makeFrame(payload: [0x31, 0x09, 0x02, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
                                         0x1d, 0x10, 0, 0, 0x22, 0, 0, 0, 0, 0, 0]))
        XCTAssertEqual(events.last, .burstDamaged)
        XCTAssertFalse(session.acknowledgeBurst())
        XCTAssertEqual(acks(log), [])
    }

    /// The real clock and timer, with a short limit.
    func testStallWithTheRealTimer() {
        let session = HistorySync(send: { _, _ in }, watch: SilenceWatch(limit: 0.6))
        let stalled = expectation(description: "stalled")
        session.onEvent = { if $0 == .stalled { stalled.fulfill() } }
        session.start()
        wait(for: [stalled], timeout: 30)
    }
}
