import XCTest
@testable import Gosling

/// The sub-second stamp (frame offsets 19-20, u16 LE in 32,768ths of a
/// second): reported for the R18/R16/R17 heads by app610 (issue #8) and
/// confirmed on our own 56,745 stored records (range 0...32440, steps of
/// a hundredth of a second). These tests pin the field and the tail
/// rework that came with it: bytes 19-20 left `undecodedTail`, the
/// constant head byte @21 stayed in.
final class HistoricalSubsecondTests: XCTestCase {

    /// A hand-built record: the stamp decodes verbatim and the head
    /// byte @21 is the first byte of the raw tail (the @19-20 pair is
    /// no longer part of it).
    func testSubsecondDecodesAndTailStartsAtTheHeadByte() throws {
        let frame = Frame(TestSupport.historicalFrame(
            HistoricalTestBytes.payload(subsecond: 21_626, headByte: 7)))
        guard case .historical(let record)? = frame?.dataPacket else {
            return XCTFail("expected a historical record")
        }
        XCTAssertEqual(record.subsecond, 21_626)
        XCTAssertEqual(record.undecodedTail.first, 7,
                       "the head byte @21 leads the tail now")
        XCTAssertEqual(record.undecodedTail.count, 60,
                       "62 tail bytes before the stamp moved out; the @21 byte stays")
    }

    /// The Dec 15 overnight fixture's six real records: every stamp is
    /// inside the 0...32767 field, and the values quantise the way the
    /// drains measured (centiseconds: multiples of ~327.68 after the
    /// strap's own rounding).
    func testOvernightFixtureSubseconds() throws {
        guard let fixture = try Fixture.bundledOrPrivate("overnight-20261215-sleep-spo2") else {
            throw XCTSkip("private capture not present")
        }
        let recs = fixture.events.compactMap { event -> HistoricalRecord? in
            guard let frame = event.parsedFrame,
                  case .historical(let record) = frame.dataPacket else { return nil }
            return record
        }
        XCTAssertEqual(recs.map(\.subsecond), [24_576, 25_231, 32_112, 983, 4_587, 32_112])
        for record in recs {
            XCTAssertLessThan(record.subsecond, 32_768,
                              "the stamp is a fraction of a second, never more")
        }
    }

    /// The strongest attestation: one strap second, several record
    /// shapes. In the Dec 14 finger capture, every frame of the same
    /// second, historical (0x12), raw ECG (0x10) or filtered ECG (0x11),
    /// carries the same stamp.
    func testRecordShapesOfOneSecondAgree() throws {
        guard let fixture = try Fixture.bundledOrPrivate("ecg-finger3") else {
            throw XCTSkip("private capture not present")
        }
        var bySecond: [UInt32: Set<UInt16>] = [:]
        for event in fixture.events where event.direction == .rx {
            guard let frame = event.parsedFrame,
                  frame.raw[8] == 0x2F,
                  [0x10, 0x11, 0x12].contains(frame.raw[9]) else { continue }
            let second = Frame.le32(frame.raw, 15)
            let stamp = Frame.le16(frame.raw, 19)
            bySecond[second, default: []].insert(stamp)
        }
        let multi = bySecond.filter { $0.value.count > 1 }
        XCTAssertTrue(multi.isEmpty,
                      "records of one second disagree on the stamp: \(multi)")
        XCTAssertGreaterThan(bySecond.count, 0, "the fixture must carry 0x2F frames")
    }
}

private enum TestSupport {
    /// Wraps a record payload in a full wire frame (header + CRCs), the
    /// same way the strap builds one.
    static func historicalFrame(_ payload: [UInt8]) -> [UInt8] {
        var header: [UInt8] = [Frame.startOfFrame, Frame.revision]
        header += Frame.le16Bytes(UInt16(payload.count + 4))
        header += Frame.le16Bytes(routing: .strapToApp)
        header += Frame.le16Bytes(Frame.crc16Modbus(Array(header[0...5])))
        return header + payload + Frame.le32Bytes(Frame.crc32(payload))
    }
}
