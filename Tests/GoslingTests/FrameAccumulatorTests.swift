import XCTest
@testable import Gosling

/// The reassembly rail: frames longer than the ATT MTU arrive as several
/// notifications, and only FrameAccumulator stitches them. The raw stream's
/// real wire shape (2026-12-14, test strap at MTU 247): a 1244-byte type-0x2B
/// record delivered as five 244-byte notifications plus a 24-byte tail.
final class FrameAccumulatorTests: XCTestCase {

    /// Build a well-formed frame: SOF, revision, correct little-endian
    /// declared length (frame.count - 8), routing, type byte, then `body`,
    /// with the real header CRC16 over the first six bytes.
    private func makeFrame(type: UInt8, tag: UInt8, body: [UInt8]) -> [UInt8] {
        var frame: [UInt8] = [0xAA, 0x01, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, type, tag] + body
        let declared = frame.count - 8
        frame[2] = UInt8(declared & 0xFF)
        frame[3] = UInt8((declared >> 8) & 0xFF)
        let crc = Frame.crc16Modbus(Array(frame[0..<6]))
        frame[6] = UInt8(crc & 0xFF)
        frame[7] = UInt8((crc >> 8) & 0xFF)
        return frame
    }

    /// A frame split at MTU boundaries reassembles byte-for-byte.
    func testFragmentedFrameReassembles() {
        // 600 bytes of payload: bigger than any real MTU, like the raw
        // stream's records.
        let frame = makeFrame(type: 0x2B, tag: 0x11, body: [UInt8](repeating: 0x5A, count: 592))
        XCTAssertEqual(frame.count, 602)

        var acc = FrameAccumulator()
        // Feed it in 60-byte notifications, the way CoreBluetooth would.
        var emitted: [[UInt8]] = []
        var index = 0
        while index < frame.count {
            let end = min(index + 60, frame.count)
            emitted += acc.consume(Array(frame[index..<end]))
            index = end
        }
        XCTAssertEqual(emitted.count, 1)
        XCTAssertEqual(emitted.first, frame)
        XCTAssertTrue(acc.pending.isEmpty)
    }

    /// An incomplete tail stays buffered until the rest arrives.
    func testPartialFrameWaits() {
        let frame = makeFrame(type: 0x24, tag: 0x01, body: [0xAA, 0xBB, 0xCC, 0xDD])
        var acc = FrameAccumulator()
        XCTAssertTrue(acc.consume(Array(frame[0..<10])).isEmpty)
        XCTAssertEqual(acc.pending.count, 10)
        let emitted = acc.consume(Array(frame[10...]))
        XCTAssertEqual(emitted.count, 1)
        XCTAssertEqual(emitted.first, frame)
    }

    /// Multiple complete frames in one notification both emit, in order.
    func testTwoFramesOneNotification() {
        var acc = FrameAccumulator()
        let emitted = acc.consume(makeFrame(type: 0x24, tag: 0x11, body: [])
            + makeFrame(type: 0x24, tag: 0x22, body: []))
        XCTAssertEqual(emitted.count, 2)
        XCTAssertEqual(emitted[0][9], 0x11)
        XCTAssertEqual(emitted[1][9], 0x22)
    }

    /// A non-SOF byte at the head is resynced past, not held forever.
    func testResyncsPastStrayBytes() {
        var acc = FrameAccumulator()
        let frame = makeFrame(type: 0x24, tag: 0x01, body: [])
        let emitted = acc.consume([0xAA, 0xBB] + frame) // a stray pair first
        XCTAssertEqual(emitted.count, 1)
        XCTAssertEqual(emitted.first, frame)
    }

    /// A long multi-frame stream: fifteen Gosling-built frames with filler
    /// payloads (0xA5) arrive in small notification-sized chunks; every
    /// frame emits whole and in order. Synthetic on purpose: the wire shape
    /// (many frames in a row) is what matters, not captured content.
    func testLongMultiFrameStreamReassemblesInOrder() {
        var stream: [UInt8] = []
        var expected: [[UInt8]] = []
        for i in 0..<15 {
            let frame = Frame.build(command: 0x24,
                                    params: [UInt8(i)] + [UInt8](repeating: 0xA5, count: 120))
            XCTAssertEqual(frame.count, 136) // 8-byte header + 3-byte cmd + 121 params + 4-byte CRC32
            stream += frame
            expected.append(frame)
        }
        var acc = FrameAccumulator()
        var emitted: [[UInt8]] = []
        var index = 0
        while index < stream.count {
            let end = min(index + 37, stream.count) // an odd chunk size on purpose
            emitted += acc.consume(Array(stream[index..<end]))
            index = end
        }
        XCTAssertEqual(emitted.count, 15)
        XCTAssertEqual(emitted, expected)
        XCTAssertTrue(acc.pending.isEmpty)
    }

    /// An impossibly large declared length drops that SOF and resyncs.
    func testHugeDeclaredLengthResyncs() {
        var acc = FrameAccumulator()
        var frame = makeFrame(type: 0x24, tag: 0x01, body: [])
        // Corrupt the length to > 8 KB and recompute the header CRC, so the
        // false length (not a failed CRC) is what forces the resync.
        frame[2] = 0xFF; frame[3] = 0xFF
        let crc = Frame.crc16Modbus(Array(frame[0..<6]))
        frame[6] = UInt8(crc & 0xFF); frame[7] = UInt8((crc >> 8) & 0xFF)
        let emitted = acc.consume(frame + makeFrame(type: 0x24, tag: 0x02, body: []))
        XCTAssertEqual(emitted.count, 1)
        XCTAssertEqual(emitted.first?[9], 0x02)
    }
}
