import XCTest
@testable import Gosling

final class HistoryTests: XCTestCase {
    /// Builds a type-0x31 frame with correct CRCs, the way the strap would
    /// send it: header + payload (type, seq, meta, timestamp, ...) + CRC32.
    private func makeFrame(payload: [UInt8]) -> Frame {
        var padded = payload
        let pad = (4 - payload.count % 4) % 4
        padded += repeatElement(0x00, count: pad)
        var bytes: [UInt8] = [0xAA, 0x01]
        func le16(_ v: UInt16) -> [UInt8] { [UInt8(v & 0xFF), UInt8(v >> 8)] }
        bytes += le16(UInt16(padded.count + 4))           // length: payload incl. CRC32
        bytes += le16(0x0001)                             // routing strap -> app
        bytes += le16(Frame.crc16Modbus(Array(bytes[0...5])))
        bytes += padded
        bytes += le16(UInt16(Frame.crc32(padded) & 0xFFFF))
        bytes += le16(UInt16(Frame.crc32(padded) >> 16))
        return Frame(bytes)!
    }

    func testHistoryEndParsesAndBuildsAckParams() throws {
        // A HISTORY_END, 24 bytes of inner payload, the way the strap sends
        // it: type, seq, meta, timestamp, a 6-byte gap nothing
        // never reads, then the raw sector:offset the app must ACK.
        let ts: [UInt8] = [0x06, 0x1d, 0x6b, 0x47]        // 0x476b1d06 LE
        let gap: [UInt8] = [0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0xFF]
        let sector: [UInt8] = [0x1c, 0x10, 0x00, 0x00]
        let offset: [UInt8] = [0x21, 0x00, 0x00, 0x00]
        let tail: [UInt8] = [0x01, 0x02, 0x03]
        let payload = [0x31, 0x07, 0x02] + ts + gap + sector + offset + tail
        let frame = makeFrame(payload: payload)
        XCTAssertEqual(frame.kind, .historyEvent)
        let event = try XCTUnwrap(frame.historyEvent)
        XCTAssertEqual(event.meta, .end)
        XCTAssertEqual(event.seq, 0x07)
        XCTAssertEqual(event.timestamp, 0x476b1d06)
        XCTAssertEqual(event.sector, sector, "sector bytes stay raw for the ACK")
        XCTAssertEqual(event.offset, offset)
        XCTAssertEqual(event.ackParams, [0x01] + sector + offset,
                       "the 0x17 ACK params: status then the raw sector:offset")
    }

    func testHistoryCompleteCarriesNoSector() throws {
        let payload: [UInt8] = [0x31, 0x08, 0x03, 0x06, 0x1d, 0x6b, 0x47]
        let event = try XCTUnwrap(makeFrame(payload: payload).historyEvent)
        XCTAssertEqual(event.meta, .complete)
        XCTAssertNil(event.sector)
        XCTAssertNil(event.ackParams)
    }

    func testStartEventParses() throws {
        let payload: [UInt8] = [0x31, 0x06, 0x01, 0x06, 0x1d, 0x6b, 0x47]
        let event = try XCTUnwrap(makeFrame(payload: payload).historyEvent)
        XCTAssertEqual(event.meta, .start)
        XCTAssertEqual(event.timestamp, 0x476b1d06)
    }

    func testHistoryEventIsDistinctFromEventAndResponse() throws {
        let payload: [UInt8] = [0x31, 0x01, 0x03, 0x06, 0x1d, 0x6b, 0x47]
        let frame = makeFrame(payload: payload)
        XCTAssertNil(frame.event)
        XCTAssertNil(frame.response)
        XCTAssertNotNil(frame.historyEvent)
    }
}
