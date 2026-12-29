import XCTest
@testable import Gosling

/// Builds a frame with correct CRCs the way the strap sends it, with
/// strap -> app routing. Shared by the record test files. `align: false`
/// leaves out the padding to 4 bytes, for frames of an exact odd length.
func makeTestFrame(payload: [UInt8], align: Bool = true) -> Frame {
    var padded = payload
    let pad = align ? (4 - payload.count % 4) % 4 : 0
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

/// Thrown by the record tests' helpers when a frame does not decode as the
/// shape under test, so a broken decoder fails the test. (An `XCTSkip` here
/// once made it pass as skipped.)
struct WrongShape: Error { let expected: String }

/// The facade: one wire type (0x2F), several shapes, one marker byte
/// tells them apart.
final class DataPacketTests: XCTestCase {
    func testHistoricalMarkerSelectsHistoricalRecord() throws {
        let frame = makeTestFrame(payload: HistoricalTestBytes.payload())
        XCTAssertEqual(frame.kind, .data)
        guard let packet = frame.dataPacket else { return XCTFail("no dataPacket") }
        guard case .historical(let record) = packet else {
            return XCTFail("expected .historical, got \(packet)")
        }
        XCTAssertEqual(record.recordIndex, 0x011A_045E)
        XCTAssertEqual(record.unixTime, 1_797_262_157)
        XCTAssertEqual(record.heartRate, 58)
    }

    func testRealTimeMarkerSelectsRealtimeRecord() throws {
        let frame = makeTestFrame(payload: RealtimeTestBytes.payload())
        guard let packet = frame.dataPacket else { return XCTFail("no dataPacket") }
        guard case .realTime(let record) = packet else {
            return XCTFail("expected .realTime, got \(packet)")
        }
        XCTAssertEqual(record.recordIndex, 0x011A_05CB)
        XCTAssertEqual(record.burstIndex, 5)
    }

    func testCommonHeadIsReachableWithoutSwitching() throws {
        let historical = try XCTUnwrap(makeTestFrame(payload: HistoricalTestBytes.payload()).dataPacket)
        let realTime = try XCTUnwrap(makeTestFrame(payload: RealtimeTestBytes.payload()).dataPacket)
        XCTAssertEqual(historical.recordIndex, 0x011A_045E)
        XCTAssertEqual(realTime.recordIndex, 0x011A_05CB)
        XCTAssertEqual(historical.date, Date(timeIntervalSince1970: 1_797_262_157))
        XCTAssertEqual(realTime.date, Date(timeIntervalSince1970: 1_797_262_500))
        XCTAssertEqual(historical.heartRate, 58)
        XCTAssertNil(realTime.heartRate, "the real-time record carries no heart rate (issue #2)")
    }

    func testUnknownMarkerIsNil() {
        var p = HistoricalTestBytes.payload()
        p[1] = 0x13                                       // neither 0x12 nor 0x1a
        XCTAssertNil(makeTestFrame(payload: p).dataPacket)
    }

    func testHistoricalFrameTooShortIsNil() {
        var p = HistoricalTestBytes.payload()
        p.removeSubrange(60...)                           // no longer a full record
        XCTAssertNil(makeTestFrame(payload: p).dataPacket)
    }

    func testRealTimeFrameTooShortIsNil() {
        var p = RealtimeTestBytes.payload()
        p.removeSubrange(40...)                           // no longer a full burst
        XCTAssertNil(makeTestFrame(payload: p).dataPacket)
    }

    func testDataPacketIsDistinctFromOtherKinds() throws {
        let frame = makeTestFrame(payload: HistoricalTestBytes.payload())
        XCTAssertNil(frame.event)
        XCTAssertNil(frame.historyEvent)
        XCTAssertNotNil(frame.dataPacket)
    }
}