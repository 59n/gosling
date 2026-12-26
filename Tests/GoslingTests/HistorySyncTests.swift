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

    private func makeSession() -> (HistorySync, SentLog) {
        let log = SentLog()
        let session = HistorySync { command, params in
            log.entries.append((command, params))
        }
        return (session, log)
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

        session.ingest(makeFrame(payload: [0x31, 0x06, 0x01, 0x06, 0x1d, 0x6b, 0x47]))
        session.ingest(recordFrame())
        session.ingest(recordFrame())
        session.ingest(endFrame())
        session.ingest(makeFrame(payload: [0x31, 0x08, 0x03, 0x06, 0x1d, 0x6b, 0x47]))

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
        session.ingest(makeFrame(payload: [0x31, 0x08, 0x03, 0x06, 0x1d, 0x6b, 0x47]))
        let before = log.entries.count
        session.ingest(recordFrame())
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
        session.ingest(recordFrame())
        XCTAssertEqual(session.recordCount, 0, "frames after the abort are ignored")
        XCTAssertEqual(dropped, false)
    }

    func testStopAfterRecordsEndsTheSessionAtTheCap() {
        let (session, log) = makeSession()
        session.start()
        session.stopAfterRecords = 2
        var events: [HistorySync.Event] = []
        session.onEvent = { events.append($0) }

        session.ingest(recordFrame())                     // 1st: under the cap
        session.ingest(recordFrame())                     // 2nd: hits the cap
        XCTAssertEqual(session.recordCount, 2)
        XCTAssertTrue(session.finished)
        XCTAssertEqual(log.entries.last?.command, 0x14,
                       "the cap stops the session with the same abort abort() uses")
        guard case .complete(let n)? = events.last else { XCTFail("expected complete"); return }
        XCTAssertEqual(n, 2)

        session.ingest(recordFrame())                     // late frames ignored
        XCTAssertEqual(session.recordCount, 2)
    }

    func testNoCapDrainsEverything() {
        let (session, _) = makeSession()
        session.start()
        var events: [HistorySync.Event] = []
        session.onEvent = { events.append($0) }
        for _ in 0..<5 { session.ingest(recordFrame()) }
        session.ingest(endFrame())
        XCTAssertFalse(session.finished, "without stopAfterRecords the END, not a cap, finishes it")
        session.ingest(makeFrame(payload: [0x31, 0x08, 0x03, 0x06, 0x1d, 0x6b, 0x47]))
        guard case .complete = events.last else { XCTFail("expected complete from the END"); return }
    }

    func testLinkDropEndsTheSession() {
        let (session, _) = makeSession()
        session.start()
        var events: [HistorySync.Event] = []
        session.onEvent = { events.append($0) }
        session.noteLinkDropped()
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
        var events: [HistorySync.Event] = []
        session.onEvent = { events.append($0) }
        session.ingest(recordFrame())
        session.ingest(endFrame())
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
        session.ingest(endFrame())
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
        session.ingest(endFrame())
        session.abort()
        XCTAssertFalse(session.hasPendingAck)
        XCTAssertFalse(session.acknowledgeBurst(), "no ack after an abort")
        XCTAssertFalse(log.entries.contains { $0.command == 0x17 })
    }

    func testHeldAckIsDroppedOnLinkDrop() {
        let (session, log) = makeSession()
        session.holdAcks = true
        session.start()
        session.ingest(endFrame())
        session.noteLinkDropped()
        XCTAssertFalse(session.acknowledgeBurst(), "no ack on a link that is gone")
        XCTAssertFalse(log.entries.contains { $0.command == 0x17 })
    }

    func testHeldAckIsDroppedAtTheRecordCap() {
        let (session, log) = makeSession()
        session.holdAcks = true
        session.stopAfterRecords = 2
        session.start()
        session.ingest(recordFrame())
        session.ingest(endFrame())
        session.ingest(recordFrame())                     // the cap aborts
        XCTAssertTrue(session.finished)
        XCTAssertFalse(session.acknowledgeBurst())
        XCTAssertFalse(log.entries.contains { $0.command == 0x17 })
    }

    // MARK: unparsed records: never dropped silently

    /// A 0x2F frame whose record type Gosling does not know (marker byte
    /// 0x14 here): the raw frame arrives as ``HistorySync/Event/unparsedRecord(_:)``,
    /// counted separately from ``HistorySync/recordCount``, and the burst
    /// still acks as before so the strap frees the record like any other.
    func testUnknownRecordTypeIsHandedOverNotDropped() {
        let (session, log) = makeSession()
        session.start()
        var events: [HistorySync.Event] = []
        session.onEvent = { events.append($0) }

        // Type 0x2F, marker 0x14: none of 0x12/0x1a/0x11/0x16/0x10, so the
        // data-packet parse fails and the session must still report it.
        session.ingest(makeFrame(payload: [0x2F, 0x14, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00]))
        session.ingest(endFrame())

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

    // MARK: retire: a newer session replaces this one

    func testRetireReportsSupersededOnceAndSendsNothing() {
        let (session, log) = makeSession()
        session.start()
        var events: [HistorySync.Event] = []
        session.onEvent = { events.append($0) }
        let afterStart = log.entries.count

        session.retire()
        XCTAssertTrue(session.finished)
        XCTAssertEqual(events.count, 1)
        guard case .superseded = events[0] else { XCTFail("expected superseded"); return }
        XCTAssertEqual(log.entries.count, afterStart, "retire sends no command: the new session's start() aborts first")

        session.retire()                                 // a finished session ignores it
        XCTAssertEqual(events.count, 1, "superseded fires exactly once")
        session.ingest(recordFrame())                    // late frames ignored
        XCTAssertEqual(session.recordCount, 0)
        XCTAssertEqual(session.unparsedRecordCount, 0)
    }

    func testRetireDropsTheHeldAck() {
        let (session, log) = makeSession()
        session.holdAcks = true
        session.start()
        session.ingest(endFrame())
        XCTAssertTrue(session.hasPendingAck)

        session.retire()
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

        session.ingest(startFrame())
        session.ingest(recordFrame())
        session.noteDamagedFrame(damaged)
        session.ingest(endFrame())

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
    func testSameBurstDamagedTwiceIsAcked() {
        let (first, firstLog) = makeSession()
        first.start()
        var refused: [UInt8]?
        first.onBurstRefused = { refused = $0 }
        let damaged = damagedFrameBytes()
        first.ingest(startFrame())
        first.noteDamagedFrame(damaged)
        first.ingest(endFrame())
        XCTAssertTrue(first.finished)
        XCTAssertFalse(firstLog.entries.contains { $0.command == 0x17 })
        XCTAssertEqual(refused, expectedAck, "the refused params go to Strap")

        let (second, secondLog) = makeSession()
        second.refusedAckParams = refused
        second.start()
        var events: [HistorySync.Event] = []
        second.onEvent = { events.append($0) }
        second.ingest(startFrame())
        second.noteDamagedFrame(damaged)
        second.ingest(endFrame())

        XCTAssertEqual(secondLog.entries.filter { $0.command == 0x17 }.first?.params, expectedAck)
        XCTAssertTrue(events.contains(.burstEnd))
        XCTAssertFalse(events.contains(.burstDamaged))
        XCTAssertFalse(second.finished, "the session carries on: the burst was acked")
    }

    /// A clean resend of the refused burst acks as normal: the remembered
    /// params must not distort an undamaged burst.
    func testCleanResendOfTheRefusedBurstIsAcked() {
        let (session, log) = makeSession()
        session.refusedAckParams = expectedAck
        session.start()
        var events: [HistorySync.Event] = []
        session.onEvent = { events.append($0) }

        session.ingest(startFrame())
        session.ingest(recordFrame())
        session.ingest(endFrame())

        XCTAssertEqual(log.entries.filter { $0.command == 0x17 }.first?.params, expectedAck)
        XCTAssertTrue(events.contains(.burstEnd))
        XCTAssertFalse(session.finished)
    }

    /// A damaged frame outside a burst is ignored: it marks nothing, reports
    /// nothing, and the next burst acks as normal.
    func testDamagedFrameOutsideABurstIsIgnored() {
        let (session, log) = makeSession()
        session.start()
        var events: [HistorySync.Event] = []
        session.onEvent = { events.append($0) }

        session.noteDamagedFrame(damagedFrameBytes())
        XCTAssertEqual(events, [], "outside a burst the damaged bytes mark nothing")

        session.ingest(startFrame())
        session.ingest(endFrame())
        XCTAssertEqual(log.entries.filter { $0.command == 0x17 }.first?.params, expectedAck)
        XCTAssertTrue(events.contains(.burstEnd))
    }

    /// With holdAcks a damaged burst is refused without holding an ack: no
    /// pendingAck, and acknowledgeBurst() has nothing to send.
    func testHoldAcksRefusesTheDamagedBurstWithoutHoldingAnAck() {
        let (session, log) = makeSession()
        session.holdAcks = true
        session.start()
        session.ingest(startFrame())
        session.noteDamagedFrame(damagedFrameBytes())
        session.ingest(endFrame())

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
        session.refusedAckParams = expectedAck
        session.start()
        session.ingest(startFrame())
        session.noteDamagedFrame(damagedFrameBytes())
        session.ingest(endFrame())

        XCTAssertTrue(session.hasPendingAck, "the second damage is treated normally: the ack is held")
        XCTAssertTrue(session.acknowledgeBurst())
        XCTAssertEqual(log.entries.last?.command, 0x17)
        XCTAssertEqual(log.entries.last?.params, expectedAck)
    }

    /// The damaged flag resets at each START: a damage in one burst does not
    /// carry into the next burst's END.
    func testDamagedFlagResetsAtEachStart() {
        let (session, log) = makeSession()
        session.start()
        session.ingest(startFrame())
        session.noteDamagedFrame(damagedFrameBytes())
        session.ingest(startFrame())          // a new burst: the flag resets
        session.ingest(endFrame())

        XCTAssertEqual(log.entries.filter { $0.command == 0x17 }.first?.params, expectedAck,
                       "the damage marked the first burst; the second acks as normal")
    }
}
