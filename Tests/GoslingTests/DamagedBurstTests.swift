import CoreBluetooth
import XCTest
@testable import Gosling

/// The damaged-burst flow end to end through ``Strap``: bytes that fail the
/// frame parse reach the open history session (via ingestFrameBytes, the
/// same entry the notification path uses), the session refuses the burst's
/// ack, and Strap remembers the refused params so the next session treats
/// the same burst damaged again as normal. No Bluetooth: headless, the
/// session's writes go through Strap.send and are logged as "not sent", so
/// the session state and the log carry the assertions.
@MainActor
final class DamagedBurstTests: XCTestCase {
    /// The ackParams of the ``endFrame()`` below.
    private let expectedAck: [UInt8] = [0x01, 0x1c, 0x10, 0x00, 0x00, 0x21, 0x00, 0x00, 0x00]

    /// Builds a strap->app push frame with correct CRCs, the way the strap
    /// sends it (same helper shape as HistorySyncTests).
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

    private func startFrame() -> Frame {
        makeFrame(payload: [0x31, 0x06, 0x01, 0x06, 0x1d, 0x6b, 0x47])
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

    /// One historical data record: the golden night record's values, built
    /// by the shared test-bytes helper.
    private func recordFrame() -> Frame {
        makeFrame(payload: HistoricalTestBytes.payload())
    }

    /// A well-formed frame damaged on the wire: one payload byte flipped,
    /// so the CRC32 fails and Frame(bytes) returns nil.
    private func damagedBytes() -> [UInt8] {
        var raw = makeFrame(payload: [0x2F, 0x12, 0x00, 0x00, 0x00, 0x00]).raw
        raw[12] ^= 0xFF
        XCTAssertNil(Frame(raw), "the damaged bytes must fail the frame parse")
        return raw
    }

    /// A damaged burst through ingestFrameBytes: no ack (no 0x17 in the log,
    /// headless sends are logged), the session ends, and Strap remembers the
    /// refused params for the next session.
    func testDamagedBurstThroughStrapIsNotAcked() {
        let strap = Strap()
        var logs: [String] = []
        strap.onLog = { logs.append($0) }
        let session = strap.syncHistory()
        var events: [HistorySync.Event] = []
        session.onEvent = { events.append($0) }
        let damaged = damagedBytes()

        strap.ingestFrameBytes(startFrame().raw)
        strap.ingestFrameBytes(damaged)
        strap.ingestFrameBytes(endFrame().raw)

        XCTAssertTrue(session.finished)
        XCTAssertFalse(session.hasPendingAck)
        XCTAssertTrue(events.contains(.damagedFrame(damaged)),
                      "the damaged bytes reach the session as they arrive")
        XCTAssertTrue(events.contains(.burstDamaged))
        XCTAssertFalse(events.contains(.burstEnd))
        XCTAssertEqual(strap.refusedBurstAckParams, expectedAck)
        XCTAssertFalse(logs.contains { $0.contains("0x17") },
                       "no ack went out for the damaged burst")
    }

    /// A frame of an unknown type with good checksums is not damage: the
    /// burst is acked as usual.
    func testIntactFrameOfUnknownTypeDoesNotRefuseTheBurst() {
        let strap = Strap()
        var logs: [String] = []
        strap.onLog = { logs.append($0) }
        let session = strap.syncHistory()
        // Type 0x36: rebuild a good frame with that type byte and a new CRC32.
        var unknown = makeFrame(payload: [0x2F, 0x12, 0x00, 0x00, 0x00, 0x00]).raw
        unknown[8] = 0x36
        let crc = Frame.crc32(Array(unknown[8..<(unknown.count - 4)]))
        for i in 0..<4 { unknown[unknown.count - 4 + i] = UInt8((crc >> (8 * UInt32(i))) & 0xFF) }
        XCTAssertNil(Frame(unknown))

        strap.ingestFrameBytes(startFrame().raw)
        strap.ingestFrameBytes(unknown)
        strap.ingestFrameBytes(endFrame().raw)

        XCTAssertFalse(session.finished)
        XCTAssertTrue(logs.contains { $0.contains("0x17") }, "the burst was acked")
    }

    /// The next session receives the same burst: damaged again, it is
    /// treated normally and acked, and the memory clears.
    func testRefusedBurstDamagedAgainInNextSessionIsAcked() {
        let strap = Strap()
        var logs: [String] = []
        strap.onLog = { logs.append($0) }
        let first = strap.syncHistory()
        strap.ingestFrameBytes(startFrame().raw)
        strap.ingestFrameBytes(damagedBytes())
        strap.ingestFrameBytes(endFrame().raw)
        XCTAssertEqual(strap.refusedBurstAckParams, expectedAck)
        XCTAssertTrue(first.finished)

        let second = strap.syncHistory()
        var events: [HistorySync.Event] = []
        second.onEvent = { events.append($0) }
        strap.ingestFrameBytes(startFrame().raw)
        strap.ingestFrameBytes(damagedBytes())
        strap.ingestFrameBytes(endFrame().raw)

        XCTAssertTrue(logs.contains { $0.contains("0x17") },
                      "the same burst damaged again is acked: a permanently bad record "
                      + "cannot block the sync for ever")
        XCTAssertNil(strap.refusedBurstAckParams, "the memory clears once that burst is acked")
        XCTAssertTrue(events.contains(.burstEnd))
        XCTAssertFalse(events.contains(.burstDamaged))
        XCTAssertFalse(second.finished)
    }

    /// A clean resend of the refused burst acks, and the memory clears with
    /// the ack.
    func testCleanResendClearsTheMemoryWhenAcked() {
        let strap = Strap()
        strap.syncHistory()
        strap.ingestFrameBytes(startFrame().raw)
        strap.ingestFrameBytes(damagedBytes())
        strap.ingestFrameBytes(endFrame().raw)
        XCTAssertEqual(strap.refusedBurstAckParams, expectedAck)

        strap.syncHistory()
        strap.ingestFrameBytes(startFrame().raw)
        strap.ingestFrameBytes(recordFrame().raw)
        strap.ingestFrameBytes(endFrame().raw)

        XCTAssertNil(strap.refusedBurstAckParams,
                     "a clean burst with the same params acks and clears the memory")
    }

    // MARK: bytes in, through the reassembly

    private let dataChannel = CBUUID(string: "fd4b0005-cce1-4033-93ce-002d5875f58a")
    private let eventChannel = CBUUID(string: "fd4b0004-cce1-4033-93ce-002d5875f58a")

    private func openSession(_ strap: Strap) -> (HistorySync, () -> [HistorySync.Event]) {
        let session = strap.syncHistory()
        var events: [HistorySync.Event] = []
        session.onEvent = { events.append($0) }
        return (session, { events })
    }

    /// Half a record in the data buffer when the END arrives elsewhere.
    func testHalfARecordAtTheEndRefusesTheBurst() {
        let strap = Strap()
        let (session, events) = openSession(strap)
        let half = Array(recordFrame().raw.prefix(60))
        strap.ingestNotification(startFrame().raw, on: eventChannel)
        strap.ingestNotification(half, on: dataChannel)
        strap.ingestNotification(endFrame().raw, on: eventChannel)

        XCTAssertTrue(session.finished)
        XCTAssertEqual(events(), [.burstStart, .damagedFrame(half), .burstDamaged])
        XCTAssertEqual(strap.refusedBurstAckParams, expectedAck)
        XCTAssertTrue(strap.fragmentBuffers.isEmpty, "the half must not swallow later frames")
    }

    /// Bytes behind the END in the same notification came after the burst.
    func testBytesBehindTheEndAreNotALoss() {
        let strap = Strap()
        let (session, events) = openSession(strap)
        strap.ingestNotification(startFrame().raw, on: dataChannel)
        strap.ingestNotification(endFrame().raw + startFrame().raw.prefix(6), on: dataChannel)
        XCTAssertFalse(session.finished)
        XCTAssertEqual(events(), [.burstStart, .burstEnd])
        strap.ingestNotification(startFrame().raw.dropFirst(6), on: dataChannel)
        XCTAssertEqual(events().last, .burstStart, "the next frame joins up as usual")
    }

    /// A long frame lost its tail and holds the record and the END behind it
    /// back. When the strap goes quiet they are freed.
    func testFramesStuckBehindATruncatedFrameAreFreedWhenQuiet() {
        let strap = Strap()
        let (session, events) = openSession(strap)
        let long = makeFrame(payload: [0x2F, 0x10] + [UInt8](repeating: 0xAA, count: 1500)).raw
        strap.ingestNotification(startFrame().raw, on: dataChannel)
        strap.ingestNotification(long.prefix(244), on: dataChannel)
        strap.ingestNotification(recordFrame().raw, on: dataChannel)
        strap.ingestNotification(endFrame().raw, on: dataChannel)
        XCTAssertEqual(events(), [.burstStart])

        session.onQuiet?()
        XCTAssertEqual(session.recordCount, 1, "the record behind it survives")
        XCTAssertTrue(events().contains(.damagedFrame(Array(long.prefix(244)))))
        XCTAssertEqual(events().last, .burstDamaged)
        XCTAssertEqual(strap.refusedBurstAckParams, expectedAck)
    }

    // MARK: a live frame that is still arriving

    /// A live raw sample, longer than one notification.
    private func liveFrame(fill: UInt8 = 0x5A) -> [UInt8] {
        makeFrame(payload: [0x2B, 0x15] + [UInt8](repeating: fill, count: 1230)).raw
    }

    /// The START and END sit behind half a frame while the records arrive on
    /// another characteristic. None of those records was handed over.
    func testAStartHeldUpBehindAHalfFrameIsNotAcked() {
        let longRecord = makeFrame(payload: RawEcgTestBytes.payload()).raw
        for old in [liveFrame(), longRecord] {
            let strap = Strap()
            var logs: [String] = []
            strap.onLog = { logs.append($0) }
            strap.ingestNotification(old.prefix(244), on: eventChannel)
            for _ in 0..<2 {   // the second session must not tolerate it either
                let (session, events) = openSession(strap)
                strap.ingestNotification(startFrame().raw, on: eventChannel)
                for _ in 0..<50 { strap.ingestNotification(recordFrame().raw, on: dataChannel) }
                strap.ingestNotification(endFrame().raw, on: eventChannel)
                session.onQuiet?()
                XCTAssertFalse(logs.contains { $0.contains("0x17") })
                XCTAssertEqual(events().last, .burstDamaged)
                strap.ingestNotification(old.prefix(244), on: eventChannel)
            }
        }
    }

    /// The same after an aborted sync, whose END lands behind the half frame.
    func testAnOldEndBehindTheHalfFrameChangesNothing() {
        let strap = Strap()
        var logs: [String] = []
        strap.onLog = { logs.append($0) }
        let (first, _) = openSession(strap)
        strap.ingestNotification(startFrame().raw, on: eventChannel)
        strap.ingestNotification(recordFrame().raw, on: dataChannel)
        strap.ingestNotification(liveFrame().prefix(244), on: eventChannel)
        first.abort()
        strap.ingestNotification(endFrame().raw, on: eventChannel)

        let (session, events) = openSession(strap)
        strap.ingestNotification(startFrame().raw, on: eventChannel)
        for _ in 0..<50 { strap.ingestNotification(recordFrame().raw, on: dataChannel) }
        strap.ingestNotification(endFrame().raw, on: eventChannel)
        session.onQuiet?()
        XCTAssertFalse(logs.contains { $0.contains("0x17") })
        XCTAssertEqual(events().last, .burstDamaged)
    }

    /// A stray tail that never grows costs one refusal at most, and none when
    /// it was there before the sync began.
    func testTheSameStrayTailIsNotDoubtedForEver() {
        let strap = Strap()
        let (_, first) = openSession(strap)
        strap.ingestNotification(startFrame().raw, on: dataChannel)
        strap.ingestNotification([0x11, 0xAA], on: eventChannel)
        strap.ingestNotification(endFrame().raw, on: dataChannel)
        XCTAssertEqual(first().last, .burstDamaged)
        strap.ingestNotification([0xAA], on: eventChannel)
        for _ in 0..<3 {
            let (session, events) = openSession(strap)
            strap.ingestNotification(startFrame().raw, on: dataChannel)
            strap.ingestNotification(recordFrame().raw, on: dataChannel)
            strap.ingestNotification(endFrame().raw, on: dataChannel)
            XCTAssertEqual(events().last, .burstEnd)
            session.abort()
        }
    }

    /// Doubt at a repeated END is about that END, not about the next burst.
    func testDoubtAtARepeatedEndIsForgotten() {
        let strap = Strap()
        let (session, events) = openSession(strap)
        strap.ingestNotification(startFrame().raw, on: dataChannel)
        strap.ingestNotification(endFrame().raw, on: dataChannel)
        strap.ingestNotification([0xAA], on: eventChannel)
        strap.ingestNotification(endFrame().raw, on: dataChannel)
        strap.ingestNotification(startFrame().raw, on: dataChannel)
        strap.ingestNotification(endFrame().raw, on: dataChannel)
        XCTAssertFalse(session.finished)
        XCTAssertEqual(events().filter { $0 == .burstEnd }.count, 2)
    }

    /// Diagnostics are not frames: before, inside and between bursts they must
    /// not refuse a healthy sync.
    func testDiagnosticsAreNoDamage() {
        let strap = Strap()
        var lines = 0
        strap.onConsoleLine = { _ in lines += 1 }
        let (session, events) = openSession(strap)
        let chunks: [[UInt8]] = [[0x08, 0x02, 0xAA], [0x48, 0x11], [0x80, 0xAA, 0x01], [0xC0, 0x00, 0xAA]]
        for chunk in chunks { strap.ingestNotification(chunk, on: Channel.memoryFault) }
        for _ in 0..<2 {
            strap.ingestNotification(startFrame().raw, on: dataChannel)
            for chunk in chunks { strap.ingestNotification(chunk, on: Channel.memoryFault) }
            strap.ingestNotification(recordFrame().raw, on: dataChannel)
            strap.ingestNotification(endFrame().raw, on: dataChannel)
        }
        XCTAssertFalse(session.finished)
        XCTAssertEqual(events().filter { $0 == .burstEnd }.count, 2)
        XCTAssertEqual(lines, 0)
    }

    func testAnEmptyNotificationKeepsTheDoubt() {
        let strap = Strap()
        let (_, events) = openSession(strap)
        strap.ingestNotification(startFrame().raw, on: eventChannel)
        strap.ingestNotification(liveFrame().prefix(244), on: dataChannel)
        strap.ingestNotification(recordFrame().raw.prefix(5), on: dataChannel)
        strap.ingestNotification([], on: dataChannel)
        strap.ingestNotification(endFrame().raw, on: eventChannel)
        XCTAssertEqual(events().last, .burstDamaged)
    }

    func testALiveFragmentEndingInAStartByteIsNoDoubt() {
        for tail in [[0xAA], [0xAA, 0x01]] as [[UInt8]] {
            let strap = Strap()
            let (session, events) = openSession(strap)
            strap.ingestNotification(startFrame().raw, on: eventChannel)
            strap.ingestNotification(liveFrame().prefix(240) + tail, on: dataChannel)
            strap.ingestNotification(endFrame().raw, on: eventChannel)
            XCTAssertEqual(events(), [.burstStart, .burstEnd])
            XCTAssertFalse(session.finished)
        }
    }

    func testARecordStartBehindATruncatedLiveFrameStillRefuses() {
        for length in 1...8 {
            let strap = Strap()
            let (_, events) = openSession(strap)
            strap.ingestNotification(startFrame().raw, on: eventChannel)
            strap.ingestNotification(liveFrame().prefix(244), on: dataChannel)
            strap.ingestNotification(recordFrame().raw.prefix(length), on: dataChannel)
            strap.ingestNotification(endFrame().raw, on: eventChannel)
            XCTAssertEqual(events().last, .burstDamaged, "\(length) bytes")
        }
    }

    func testHalfALiveFrameAtTheEndIsLeftAlone() {
        let strap = Strap()
        let (session, events) = openSession(strap)
        var live: [Frame] = []
        strap.onFrame = { if $0.kind == .realtimeRawData { live.append($0) } }
        strap.ingestNotification(startFrame().raw, on: eventChannel)
        strap.ingestNotification(liveFrame().prefix(244), on: dataChannel)
        strap.ingestNotification(endFrame().raw, on: eventChannel)
        XCTAssertEqual(events(), [.burstStart, .burstEnd])
        XCTAssertFalse(session.finished)
        strap.ingestNotification(liveFrame().dropFirst(244), on: dataChannel)
        XCTAssertEqual(live.map(\.raw), [liveFrame()], "and it arrives whole")
    }

    func testHalfALiveFrameIsLeftAloneWhenQuiet() {
        let strap = Strap()
        let (session, events) = openSession(strap)
        var live = 0
        strap.onFrame = { if $0.kind == .realtimeRawData { live += 1 } }
        strap.ingestNotification(startFrame().raw, on: eventChannel)
        for part in [244, 5] {
            strap.ingestNotification(liveFrame().prefix(part), on: dataChannel)
            session.onQuiet?()
            strap.ingestNotification(liveFrame().dropFirst(part), on: dataChannel)
        }
        XCTAssertEqual(live, 2)
        XCTAssertEqual(events(), [.burstStart])
    }

    func testARecordBehindATruncatedLiveFrameRefusesTheBurst() {
        for behind in [recordFrame().raw, Array(recordFrame().raw.prefix(60))] {
            let strap = Strap()
            let (session, events) = openSession(strap)
            strap.ingestNotification(startFrame().raw, on: eventChannel)
            strap.ingestNotification(liveFrame().prefix(244), on: dataChannel)
            strap.ingestNotification(behind, on: dataChannel)
            strap.ingestNotification(endFrame().raw, on: eventChannel)
            XCTAssertEqual(events().last, .burstDamaged)
            XCTAssertEqual(session.recordCount, behind.count == 60 ? 0 : 1)
        }
    }

    /// Its type has not arrived, so it may be a record: no ack. But it is not
    /// broken either, because it may just as well be a live frame.
    func testAFrameOfUnknownTypeAtTheEndRefusesTheBurstButSurvives() {
        let strap = Strap()
        let (_, events) = openSession(strap)
        var live = 0
        strap.onFrame = { if $0.kind == .realtimeRawData { live += 1 } }
        strap.ingestNotification(startFrame().raw, on: eventChannel)
        strap.ingestNotification(liveFrame().prefix(8), on: dataChannel)
        strap.ingestNotification(endFrame().raw, on: eventChannel)
        XCTAssertEqual(events(), [.burstStart, .burstDamaged])
        strap.ingestNotification(liveFrame().dropFirst(8), on: dataChannel)
        XCTAssertEqual(live, 1)
    }

    // MARK: leftovers of another download

    func testHalfARecordOfAnOldDownloadDoesNotRefuseTheFirstBurst() {
        let strap = Strap()
        let old = Array(recordFrame().raw.prefix(60))
        strap.ingestNotification(old, on: dataChannel)
        let (session, events) = openSession(strap)
        strap.ingestNotification(startFrame().raw, on: eventChannel)
        strap.ingestNotification(recordFrame().raw, on: dataChannel)
        strap.ingestNotification(endFrame().raw, on: eventChannel)
        XCTAssertEqual(events().count, 3)
        XCTAssertEqual(events().last, .burstEnd)
        XCTAssertEqual(session.recordCount, 1)
    }

    func testALiveFrameSurvivesTheFirstStart() {
        let strap = Strap()
        _ = openSession(strap)
        var live = 0
        strap.onFrame = { if $0.kind == .realtimeRawData { live += 1 } }
        strap.ingestNotification(liveFrame().prefix(244), on: dataChannel)
        strap.ingestNotification(startFrame().raw, on: eventChannel)
        strap.ingestNotification(liveFrame().dropFirst(244), on: dataChannel)
        XCTAssertEqual(live, 1)
    }

    /// The marker that ends the old session is not the new one's: a COMPLETE
    /// would end it before it began.
    func testASyncStartedFromDamagedFrameDoesNotGetTheSameMarker() {
        let strap = Strap()
        let first = strap.syncHistory()
        var second: HistorySync?
        first.onEvent = { if case .damagedFrame = $0 { second = strap.syncHistory() } }
        strap.ingestNotification(startFrame().raw, on: eventChannel)
        strap.ingestNotification(recordFrame().raw.prefix(60), on: dataChannel)
        strap.ingestNotification(makeFrame(payload: [0x31, 0x08, 0x03, 0, 0, 0, 0]).raw, on: eventChannel)
        XCTAssertNotNil(second)
        XCTAssertEqual(second?.finished, false)
        XCTAssertTrue(strap.historySession === second)
    }

    /// The positions of one strap mean other records on another.
    func testTheRefusedBurstIsForgottenWithTheStrap() {
        let strap = Strap()
        strap.connect(to: "00000000-0000-0000-0000-00000000000A")
        strap.refusedBurstAckParams = expectedAck
        strap.disconnect()
        strap.connect(to: "00000000-0000-0000-0000-00000000000A")
        XCTAssertEqual(strap.refusedBurstAckParams, expectedAck, "the same strap")
        strap.connect(to: "00000000-0000-0000-0000-00000000000B")
        XCTAssertNil(strap.refusedBurstAckParams)
        strap.disconnect()
    }

    // MARK: the session and the strap's own commands

    func testAbortHistoricalTransmitsEndsTheSession() {
        let strap = Strap()
        let (session, events) = openSession(strap)
        session.holdAcks = true
        strap.ingestFrameBytes(startFrame().raw)
        strap.ingestFrameBytes(endFrame().raw)
        XCTAssertTrue(session.hasPendingAck)
        strap.abortHistoricalTransmits()
        XCTAssertEqual(events().last, .superseded)
        XCTAssertFalse(session.acknowledgeBurst(), "no ack once the dump was stopped")
        XCTAssertNil(strap.historySession)
    }

    func testArmRawStreamEndsTheSessionOnlyWhenItStopsTheDump() {
        let strap = Strap()
        let (session, events) = openSession(strap)
        strap.armRawStream(members: [81, 106])
        XCTAssertFalse(session.finished)
        strap.armRawStream()
        XCTAssertEqual(events(), [.superseded])
    }

    func testHistorySessionIsNilWhenNothingRuns() {
        let strap = Strap()
        XCTAssertNil(strap.historySession)
        let session = strap.syncHistory()
        XCTAssertTrue(strap.historySession === session)
        var nilAtTheEnd = false
        session.onEvent = { if case .complete = $0 { nilAtTheEnd = strap.historySession == nil } }
        strap.ingestFrameBytes(startFrame().raw)
        strap.ingestFrameBytes(recordFrame().raw)
        strap.ingestFrameBytes(endFrame().raw)
        strap.ingestFrameBytes(makeFrame(payload: [0x31, 0x08, 0x03, 0, 0, 0, 0]).raw)
        XCTAssertTrue(nilAtTheEnd)
        XCTAssertNil(strap.historySession)
        XCTAssertEqual(session.recordCount, 1, "the session itself stays readable")
    }

    func testANewSyncFromTheLastEvent() {
        let strap = Strap()
        let first = strap.syncHistory()
        var second: HistorySync?
        first.onEvent = { if $0 == .burstDamaged { second = strap.syncHistory() } }
        strap.ingestFrameBytes(startFrame().raw)
        strap.ingestFrameBytes(damagedBytes())
        strap.ingestFrameBytes(endFrame().raw)
        XCTAssertNotNil(second)
        XCTAssertTrue(strap.historySession === second)
        XCTAssertEqual(second?.finished, false)
        XCTAssertEqual(second?.toleratedBurst, expectedAck, "it knows the refused burst")
    }

    /// "Superseded? Sync again" in the app must not leave two sessions open.
    func testANewSyncFromSupersededLeavesOneSession() {
        let strap = Strap()
        let first = strap.syncHistory()
        var inner: HistorySync?
        first.onEvent = { if $0 == .superseded { inner = strap.syncHistory() } }
        let outer = strap.syncHistory()
        XCTAssertNotNil(inner)
        XCTAssertTrue(outer === inner)
        XCTAssertTrue(strap.historySession === outer)
        XCTAssertFalse(outer.finished)
    }

    func testSyncWithoutALinkEndsPromptly() async {
        let strap = Strap()
        let session = strap.syncHistory()
        let dropped = expectation(description: "linkDropped")
        session.onEvent = { if $0 == .linkDropped { dropped.fulfill() } }
        await fulfillment(of: [dropped], timeout: 5)
        XCTAssertTrue(session.finished)
        XCTAssertNil(strap.historySession)
    }
}
