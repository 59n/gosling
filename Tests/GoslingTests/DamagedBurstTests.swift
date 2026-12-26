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
}