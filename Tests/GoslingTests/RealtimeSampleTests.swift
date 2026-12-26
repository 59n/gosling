import XCTest
@testable import Gosling

final class RealtimeSampleTests: XCTestCase {
    /// Builds a type-0x28 frame with correct CRCs, strap -> app routing.
    private func makeRealtimeFrame(payload: [UInt8]) -> Frame? {
        var padded = payload
        let pad = (4 - payload.count % 4) % 4
        padded += repeatElement(0x00, count: pad)
        var bytes: [UInt8] = [0xAA, 0x01]
        func le16(_ v: UInt16) -> [UInt8] { [UInt8(v & 0xFF), UInt8(v >> 8)] }
        bytes += le16(UInt16(padded.count + 4))
        bytes += le16(0x0001)
        bytes += le16(Frame.crc16Modbus(Array(bytes[0...5])))
        bytes += padded
        bytes += le16(UInt16(Frame.crc32(padded) & 0xFFFF))
        bytes += le16(UInt16(Frame.crc32(padded) >> 16))
        return Frame(bytes)
    }

    /// A full realtime payload: type byte + seq, then timestamp, subseconds,
    /// HR 72, no R-R. HR lands at params[5] (the wire has no code byte on
    /// pushes; Frame's params start one byte into the payload).
    private func realtimePayload(hr: UInt8 = 72, rrCount: UInt8 = 0, rrs: [UInt16] = []) -> [UInt8] {
        var p: [UInt8] = [0x28, 0x02]           // type, seq
        p += [0x1E, 0x4E, 0x1F, 0x6B]          // timestamp, LE u32
        p += [0x39, 0x05]                       // subseconds, LE u16
        p += [hr, rrCount]
        for v in rrs { p += [UInt8(v & 0xFF), UInt8(v >> 8)] }
        return p
    }

    func testParsesHeartRate() throws {
        let frame = try XCTUnwrap(makeRealtimeFrame(payload: realtimePayload(hr: 72)))
        XCTAssertEqual(frame.kind, .realtimeData)
        let sample = try XCTUnwrap(frame.realtimeSample)
        XCTAssertEqual(sample.heartRate, 72)
        XCTAssertEqual(sample.subsecond, 0x0539)
        XCTAssertTrue(sample.rrMillis.isEmpty)
    }

    func testParsesRRIntervals() throws {
        let frame = try XCTUnwrap(makeRealtimeFrame(
            payload: realtimePayload(hr: 65, rrCount: 2, rrs: [900, 1000])))
        let sample = try XCTUnwrap(frame.realtimeSample)
        XCTAssertEqual(sample.heartRate, 65)
        XCTAssertEqual(sample.rrMillis, [900, 1000])
    }

    func testZeroHeartRateIsNotAReading() throws {
        // The wire carries 0 while the sensor warms up: not a sample.
        let frame = try XCTUnwrap(makeRealtimeFrame(payload: realtimePayload(hr: 0)))
        let sample = try XCTUnwrap(frame.realtimeSample)
        XCTAssertNil(sample.heartRate)
    }

    func testOutOfRangeHeartRateIsIgnored() throws {
        let frame = try XCTUnwrap(makeRealtimeFrame(payload: realtimePayload(hr: 250)))
        let sample = try XCTUnwrap(frame.realtimeSample)
        XCTAssertNil(sample.heartRate)
    }

    func testShortPayloadStillYieldsAFrame() throws {
        // Truncated params: the sample parses what it can, nil HR when short.
        let frame = try XCTUnwrap(makeRealtimeFrame(payload: [0x28, 0x00, 0x1E, 0x4E]))
        XCTAssertNil(frame.realtimeSample?.heartRate)
    }

    func testNonRealtimeFrameHasNoSample() throws {
        // A type-0x2F history frame must NOT masquerade as a realtime sample.
        let frame = try XCTUnwrap(makeRealtimeFrame(payload: [0x2F] + Array(realtimePayload(hr: 72).dropFirst())))
        XCTAssertEqual(frame.kind, .data)
        XCTAssertNil(frame.realtimeSample)
    }

    /// The frame captured on the test strap 2026-12-14, the one that proved
    /// the layout: 53 bpm plus one 1048 ms R-R interval.
    func testCapturedGoldenFrame() throws {
        let bytes: [UInt8] = [
            0xAA, 0x01, 0x18, 0x00, 0x01, 0x00, 0x22, 0xE1,
            0x28, 0x02, 0x20, 0x7B, 0x1F, 0x6B, 0xC2, 0x35,
            0x35, 0x01, 0x18, 0x04, 0x00, 0x00, 0x00, 0x00,
            0x00, 0x00, 0x01, 0x00, 0x22, 0x7E, 0x41, 0x80,
        ]
        let frame = try XCTUnwrap(Frame(bytes))
        XCTAssertEqual(frame.kind, .realtimeData)
        let sample = try XCTUnwrap(frame.realtimeSample)
        XCTAssertEqual(sample.heartRate, 53)
        XCTAssertEqual(sample.rrMillis, [1048])
    }
}