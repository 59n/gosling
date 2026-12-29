import XCTest
@testable import Gosling

/// Live Steps (fw 50.44's `0xA0` toggle and the type-0x29 stream): golden
/// bytes pinned against the 2026-12-15 on-wrist live test
/// (test strap, 90 packets in 90 s).
final class LiveStepsTests: XCTestCase {
    /// The first 0x29 packet of the capture, byte for byte: counter 0,
    /// ts 1797335770, step count 8, status 0x01.
    private let firstPacketHex =
        "aa 01 1c 00 01 00 23 d1 29 01 00 00 00 00 da 2a 21 6b ae 47 08 00 01 00 00 00 00 00 00 00 00 00 ba 24 22 28"

    /// The walking packet, counter 22: step count had moved to 15.
    private let walkingPacketHex =
        "aa 01 1c 00 01 00 23 d1 29 01 16 00 00 00 f0 2a 21 6b ae 47 0f 00 01 00 00 00 00 00 00 00 00 00 4b a0 7f c8"

    /// The captured ON command frame: payload 0x01, seq 01.
    private let onCommandHex = "aa 01 08 00 00 01 e6 71 23 01 a0 01 84 39 01 4b"

    private func frame(_ hex: String) -> Frame? {
        let bytes = hex.split(separator: " ").map { UInt8($0, radix: 16)! }
        guard let frame = Frame(bytes) else {
            XCTFail("frame did not parse: \(hex)")
            return nil
        }
        return frame
    }

    func testGoldenFirstPacketParses() throws {
        let f = try XCTUnwrap(frame(firstPacketHex))
        XCTAssertEqual(f.kind, .liveSteps)
        let sample = f.liveStepsSample
        XCTAssertNotNil(sample)
        XCTAssertEqual(sample?.packetCounter, 0)
        XCTAssertEqual(sample?.unixTime, 1797335770)
        XCTAssertEqual(sample?.stepCount, 8, "the wearer's step count at stream start")
        XCTAssertEqual(sample?.status, 0x01, "0x01 in all 90 captured packets")
        XCTAssertEqual(sample?.subsecond, 18350, "0.56 s in 32,768ths")
        XCTAssertEqual(sample?.date, Date(timeIntervalSince1970: 1797335770))
    }

    func testWalkingPacketStepCountMoves() throws {
        let sample = try XCTUnwrap(frame(walkingPacketHex)?.liveStepsSample)
        XCTAssertEqual(sample.packetCounter, 22)
        XCTAssertEqual(sample.stepCount, 15,
                       "the count is REAL: 8 at start, 15 while walking, 27 later")
    }

    func testSubsecondAndPaddingStayInUndecodedTail() throws {
        let sample = try XCTUnwrap(frame(firstPacketHex)?.liveStepsSample)
        // @18-19 is the sub-second stamp (kept here for shape), then the
        // 9 zero-padding bytes. Little-endian: ae 47 = 0x47ae = 18350.
        XCTAssertEqual(sample.undecodedTail.first, 0xae)
        XCTAssertEqual(sample.undecodedTail.dropFirst().first, 0x47)
        XCTAssertEqual(sample.undecodedTail.count, 11,
                       "the u16 plus the 9 zero bytes, nothing else")
        XCTAssertEqual(sample.undecodedTail.dropFirst(2).allSatisfy { $0 == 0 }, true)
    }

    /// A shorter 0x29 packet with a good header and CRC32 is a real `Frame`
    /// but not a step sample. Lengths 24 to 26 used to crash the parser, and
    /// 23 to 26 read CRC bytes as the count or the status.
    func testShorterPacketsAreRejected() throws {
        let payload = Array(try XCTUnwrap(frame(firstPacketHex)).raw[8..<32])
        for length in 15...35 {
            let short = makeTestFrame(payload: Array(payload.prefix(length - 12)), align: false)
            XCTAssertEqual(short.kind, .liveSteps)
            XCTAssertEqual(short.raw.count, length)
            XCTAssertNil(short.liveStepsSample, "\(length) bytes")
        }
        XCTAssertNotNil(makeTestFrame(payload: payload, align: false).liveStepsSample)
    }

    /// Both toggles are answered with success. The two replies carry the
    /// echoed sequence number (1 and 2) before the result, and that 2 was once
    /// read as "result 2 for off". The check from outside the reply: the echo
    /// equals the sequence number of the command the fixture sent.
    func testBothToggleRepliesReportSuccess() throws {
        let frames = try Fixture.bundled("live-steps-20261215").events.compactMap(\.parsedFrame)
        let commands = frames.filter { $0.kind == .command }
        let replies = frames.compactMap(\.response)
        XCTAssertEqual(commands.map(\.params.first), [1, 0], "on, then off")
        XCTAssertEqual(replies.map(\.echoedSeq), commands.map(\.seq))
        XCTAssertEqual(replies.map(\.result), [.success, .success])
    }

    func testWrongKindYieldsNil() throws {
        let hello = try XCTUnwrap(frame("aa 01 08 00 00 01 e6 71 23 00 91 03 2d 35 90 62"))
        XCTAssertNil(hello.liveStepsSample)
    }

    func testOnCommandBytesMatchTheCapture() {
        XCTAssertEqual(Frame.build(command: 0xA0, params: [0x01], seq: 1),
                       onCommandHex.split(separator: " ").map { UInt8($0, radix: 16)! },
                       "toggleLiveSteps(on:) must reproduce the captured wire bytes")
    }

    func testOffCommandBytesMatchTheCapture() {
        let off = Frame.build(command: 0xA0, params: [0x00], seq: 2)
        XCTAssertEqual(off, "aa 01 08 00 00 01 e6 71 23 02 a0 00 4b b7 40 3e"
            .split(separator: " ").map { UInt8($0, radix: 16)! })
    }

    /// The bundled fixture tells the whole story: arm, stream, walk, stop.
    func testLiveStepsFixture() throws {
        let fixture = try Fixture.bundled("live-steps-20261215")
        let steps = fixture.events.compactMap { event -> LiveStepsSample? in
            guard let f = event.parsedFrame else { return nil }
            return f.liveStepsSample
        }
        XCTAssertEqual(steps.count, 4, "fixture carries first, walking, middle and last packets")
        XCTAssertEqual(steps.map(\.stepCount), [8, 15, 27, 27],
                       "the measured walk: 8 -> 15 -> 27 steps")
        XCTAssertEqual(steps.map(\.packetCounter), [0, 22, 45, 89])
        XCTAssertEqual(steps.map(\.status), [1, 1, 1, 1], "0x01 in every packet")

        let consoleText = fixture.events.compactMap(\.text).joined(separator: "\n")
        XCTAssertTrue(consoleText.contains("Live Steps Data On"),
                      "the console's arm narration must be in the fixture")
        XCTAssertTrue(consoleText.contains("Live Steps Data Off"),
                      "the console's stop narration must be in the fixture")
    }
}