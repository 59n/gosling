import XCTest
@testable import Gosling

final class FrameTests: XCTestCase {
    // MARK: - CRC check values

    func testCRC32KnownVector() {
        // "123456789" -> 0xCBF43926 is the classic zlib CRC-32 check value.
        let bytes = Array("123456789".utf8)
        XCTAssertEqual(Frame.crc32(bytes), 0xCBF43926)
    }

    func testCRC16ModbusKnownVector() {
        // The client hello header: aa 01 08 00 00 01, stored CRC e6 71 (LE).
        let header: [UInt8] = [0xAA, 0x01, 0x08, 0x00, 0x00, 0x01]
        XCTAssertEqual(Frame.crc16Modbus(header), 0x71E6)
    }

    // MARK: - Parsing real frames from the session logs

    func testClientHelloFrameParses() throws {
        // The fixed hello the app writes to fd4b0002, byte for byte from the
        // 2026-12-13 01:24 session log.
        let raw: [UInt8] = [
            0xAA, 0x01, 0x08, 0x00, 0x00, 0x01, 0xE6, 0x71,
            0x23, 0x00, 0x91, 0x03, 0x2D, 0x35, 0x90, 0x62,
        ]
        let frame = try XCTUnwrap(Frame(raw), "the captured hello frame must parse")
        XCTAssertEqual(frame.revision, 0x01)
        XCTAssertEqual(frame.routing, .appToStrap)
        XCTAssertEqual(frame.kind, .command)
        XCTAssertEqual(frame.seq, 0x00)
        XCTAssertEqual(frame.command, 0x91)
        XCTAssertEqual(frame.params, [0x03])
    }

    func testHelloReplyParsesIntoHello() throws {
        // The strap's 128-byte hello reply from the same session: serial,
        // firmware, battery and lock state, all decoded.
        let raw = helloReplyBytes()
        let frame = try XCTUnwrap(Frame(raw))
        XCTAssertEqual(frame.kind, .response)
        XCTAssertEqual(frame.command, 0x91)
        let response = try XCTUnwrap(frame.response)
        XCTAssertEqual(response.echoedSeq, 0x00)
        XCTAssertEqual(response.result, .success)
        let hello = try XCTUnwrap(Hello(response: response))
        XCTAssertEqual(hello.serial, "0000000000")
        XCTAssertEqual(hello.firmware, "50.44.1.0")
        XCTAssertEqual(hello.batteryPercent, 74.4)
        XCTAssertEqual(hello.lock, .unlocked)
        // The wire byte at offset 102 says 1: the strap felt a wrist when
        // it answered hello. The byte is the truth, whatever the desk says.
        XCTAssertEqual(hello.onWrist, true)
    }

    func testPendingHelloReplyCarriesEmptyBody() throws {
        // The strap answers hello twice: first PENDING with a zeroed body,
        // then SUCCESS with the identity. The PENDING frame still parses.
        let raw = pendingReplyBytes()
        let frame = try XCTUnwrap(Frame(raw))
        let response = try XCTUnwrap(frame.response)
        XCTAssertEqual(response.result, .pending)
    }

    func testMalformedFramesReturnNil() {
        XCTAssertNil(Frame([]))
        XCTAssertNil(Frame([0xBB, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0x09, 0x0A, 0x0B]))
        // Truncated: header claims 8 more bytes than the frame carries.
        XCTAssertNil(Frame([0xAA, 0x01, 0x08, 0x00, 0x00, 0x01, 0xE6, 0x71, 0x23, 0x00, 0x91, 0x03]))
    }

    // MARK: - Building frames

    func testBuildReproducesTheCapturedHello() {
        // build() must reproduce the captured client hello byte for byte,
        // padding and CRCs included.
        let built = Frame.build(command: 0x91, params: [0x03], seq: 0)
        let captured: [UInt8] = [
            0xAA, 0x01, 0x08, 0x00, 0x00, 0x01, 0xE6, 0x71,
            0x23, 0x00, 0x91, 0x03, 0x2D, 0x35, 0x90, 0x62,
        ]
        XCTAssertEqual(built, captured)
    }

    func testBuildPadsToFourByteAlignment() {
        // A 1-byte params block makes the payload 4 bytes: no padding.
        let built = Frame.build(command: 0x8D, params: [0x01], seq: 1)
        XCTAssertEqual(built.count, 16)
        // And it parses back.
        XCTAssertNotNil(Frame(built))
    }

    func testBuildZeroPadsAnUnalignedPayload() throws {
        // The IMU selector (106, `01 01`) makes a 5-byte payload: 3 zero
        // bytes bring it to 8. The CRC32 is zlib's own, computed in Python
        // over 23 07 6a 01 01 00 00 00, so it covers the padding.
        let built = Frame.build(command: 106, params: [0x01, 0x01], seq: 7)
        XCTAssertEqual(built.count, 20)
        XCTAssertEqual(Array(built[2...3]), [12, 0], "length counts the padding and the CRC32")
        XCTAssertEqual(Array(built[8...]), [0x23, 0x07, 0x6A, 0x01, 0x01, 0, 0, 0,
                                            0xBB, 0xE6, 0xCF, 0xFB])
        XCTAssertEqual(try XCTUnwrap(Frame(built)).params, [1, 1, 0, 0, 0])
    }

    // MARK: - Spontaneous events

    /// An event frame of 20 to 23 bytes has a good CRC but no room for the
    /// 20-byte header plus the CRC32. It used to crash the parser.
    func testEventShorterThanItsHeaderIsNil() throws {
        for length in 15...23 {
            var payload = [UInt8](repeating: 0, count: length - 12)
            payload[0] = 0x30
            let frame = makeTestFrame(payload: payload, align: false)
            XCTAssertEqual(frame.raw.count, length)
            XCTAssertNil(frame.event, "\(length) bytes")
        }
        var payload = [UInt8](repeating: 0, count: 12)
        payload[0] = 0x30
        payload[2] = 0x0E
        let event = try XCTUnwrap(makeTestFrame(payload: payload, align: false).event)
        XCTAssertEqual(event.code, 0x0E)
        XCTAssertEqual(event.body, [], "24 bytes is a whole event with an empty body")
    }

    // MARK: - Hello lock state

    /// The lock bits are read only on revision 3 replies of at least 111
    /// bytes. The real reply says unlocked, with bit 0x40 set it says locked.
    func testLockStateNeedsRevisionThreeAndFullLength() throws {
        let body = try XCTUnwrap(Frame(helloReplyBytes())?.response).body
        func lock(_ body: [UInt8]) -> Hello.LockState? {
            Hello(response: Response(echoedSeq: 0, result: .success, body: body))?.lock
        }
        XCTAssertEqual(body[0], 3)
        XCTAssertEqual(lock(body), .unlocked)
        var locked = body
        locked[103] = 0x40
        XCTAssertEqual(lock(locked), .locked)
        for revision: UInt8 in [0, 2, 4] {
            locked[0] = revision
            XCTAssertNil(lock(locked), "revision \(revision)")
        }
        XCTAssertNil(lock(Array(body.prefix(110))))
    }

    /// Offsets 16-17 of an event are the sub-second stamp, not a counter. The
    /// check is the strap's own clock grid: it counts in hundredths, so every
    /// real stamp is a whole number of 327.68 steps and below 32,768. A running
    /// counter would not be.
    func testEventSubsecondIsOnTheStrapsHundredthsGrid() throws {
        var seen = 0
        for name in ["hello-session-20261213", "link-drop-reconnect"] {
            for entry in try Fixture.bundled(name).events {
                guard let event = entry.parsedFrame?.event else { continue }
                let hundredths = (Double(event.subsecond) / 327.68).rounded()
                XCTAssertLessThan(hundredths, 100)
                XCTAssertEqual(Double(event.subsecond), hundredths * 327.68, accuracy: 1.01)
                seen += 1
            }
        }
        XCTAssertEqual(seen, 2, "both fixtures carry one event")
    }

    func testEventPacketParsesFromFixture() throws {
        // The 23:09:11 capture: a type-0x30 event the strap pushed with no
        // command asking for it. Code, strap seq and timestamp all decode.
        let fixture = try! Fixture.bundled("hello-session-20261213")
        let event = fixture.events[5]
        let frame = try XCTUnwrap(event.parsedFrame, "both CRCs must check out")
        XCTAssertEqual(frame.kind, .event)
        let packet = try XCTUnwrap(frame.event)
        XCTAssertEqual(packet.seq, 0x14)
        XCTAssertEqual(packet.code, 0x03)
        XCTAssertEqual(packet.timestamp, 1797113350)   // 2026-12-12 22:09 UTC
        XCTAssertFalse(packet.body.isEmpty)
    }

    func testEventAndResponseAreMutuallyExclusive() throws {
        // An event frame has no response shape, and a response has no event.
        let fixture = try! Fixture.bundled("hello-session-20261213")
        let eventFrame = try XCTUnwrap(fixture.events[5].parsedFrame)
        XCTAssertNil(eventFrame.response)
        let helloFrame = try XCTUnwrap(fixture.events[2].parsedFrame)
        XCTAssertNil(helloFrame.event)
        XCTAssertNil(EventPacket(frame: helloFrame), "a hello reply is no event, however long it is")
        XCTAssertNotNil(EventPacket(frame: eventFrame))
    }

    // MARK: - Fixtures

    /// The SUCCESS hello reply from the bundled fixture, byte for byte.
    func helloReplyBytes() -> [UInt8] {
        fixtureEventFrame(index: 2)
    }

    /// The PENDING hello reply from the bundled fixture, byte for byte.
    func pendingReplyBytes() -> [UInt8] {
        fixtureEventFrame(index: 1)
    }

    func fixtureEventFrame(index: Int) -> [UInt8] {
        let fixture = try! Fixture.bundled("hello-session-20261213")
        let event = fixture.events[index]
        return event.rawBytes
    }
}
