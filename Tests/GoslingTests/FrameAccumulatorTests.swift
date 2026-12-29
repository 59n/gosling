import XCTest
@testable import Gosling

/// The reassembly rail: frames longer than the ATT MTU arrive as several
/// notifications, and only FrameAccumulator stitches them. The raw stream's
/// real wire shape (2026-12-14, test strap at MTU 247): a 1244-byte type-0x2B
/// record delivered as five 244-byte notifications plus a 24-byte tail.
final class FrameAccumulatorTests: XCTestCase {

    /// Build a well-formed frame: SOF, revision, correct little-endian
    /// declared length (frame.count - 8), routing, type byte, then `body`,
    /// with the real header CRC16 over the first six bytes and the real
    /// CRC32 over the payload.
    private func makeFrame(type: UInt8, tag: UInt8, body: [UInt8]) -> [UInt8] {
        let payload = [type, tag] + body
        let declared = payload.count + 4
        var frame: [UInt8] = [0xAA, 0x01, UInt8(declared & 0xFF), UInt8(declared >> 8), 0x01, 0x00]
        frame += Frame.le16Bytes(Frame.crc16Modbus(frame))
        return frame + payload + Frame.le32Bytes(Frame.crc32(payload))
    }

    /// A frame split at MTU boundaries reassembles byte-for-byte.
    func testFragmentedFrameReassembles() {
        // 600 bytes of payload: bigger than any real MTU, like the raw
        // stream's records.
        let frame = makeFrame(type: 0x2B, tag: 0x11, body: [UInt8](repeating: 0x5A, count: 588))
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

    // MARK: damage

    private func body(_ count: Int, _ value: UInt8 = 0x5A) -> [UInt8] {
        [UInt8](repeating: value, count: count)
    }

    func testStrayBytesAreReportedInTheirPlace() {
        var acc = FrameAccumulator()
        let one = makeFrame(type: 0x2F, tag: 1, body: body(20))
        let two = makeFrame(type: 0x2F, tag: 2, body: body(20))
        XCTAssertEqual(acc.receive([0x07, 0xAA, 0xBB] + one + [0xAA, 0x01, 0x09] + two),
                       [.damage([0x07, 0xAA, 0xBB]), .frame(one), .damage([0xAA, 0x01, 0x09]), .frame(two)])
    }

    /// A frame with a wrong CRC32 is damage, and not returned as a frame.
    func testWrongPayloadChecksumIsDamage() {
        var bad = makeFrame(type: 0x2F, tag: 1, body: body(20))
        bad[12] ^= 0xFF
        var acc = FrameAccumulator()
        XCTAssertEqual(acc.receive(bad + bad), [.damage(bad), .damage(bad)], "one piece each")
        XCTAssertEqual(acc.consume(bad), [])
        XCTAssertTrue(acc.pending.isEmpty)
    }

    /// A lost fragment: the frames that slid into the gap are found again.
    func testFramesInsideTheGapOfALostFragmentSurvive() {
        let long = makeFrame(type: 0x2F, tag: 0x10, body: body(700, 0xAA))
        let short = (0..<8).map { makeFrame(type: 0x2F, tag: $0, body: body(110)) }
        var acc = FrameAccumulator()
        var pieces = acc.receive(long.prefix(244)) + acc.receive(long.suffix(long.count - 488))
        for frame in short { pieces += acc.receive(frame) }
        XCTAssertEqual(pieces.compactMap { if case .frame(let f) = $0 { return f } else { return nil } }, short)
        XCTAssertEqual(pieces.first, .damage(Array(long.prefix(244)) + long.suffix(long.count - 488)))
    }

    /// A payload may contain something that looks like a header, checksum
    /// and all. In an intact frame it changes nothing.
    func testHeaderInsideAPayloadIsLeftAlone() {
        let lookalike = Array(makeFrame(type: 0x2F, tag: 9, body: body(4000)).prefix(8))
        let frame = makeFrame(type: 0x2F, tag: 1, body: body(200) + lookalike + body(300))
        var acc = FrameAccumulator()
        XCTAssertEqual(acc.receive(frame.prefix(244)), [])
        XCTAssertEqual(acc.receive(frame.dropFirst(244)), [.frame(frame)])
    }

    /// The tail of a long frame is lost and nothing more comes to fill the
    /// gap: flush gives up on it and frees what waits behind it.
    func testFlushFreesTheFramesBehindATruncatedOne() {
        let long = makeFrame(type: 0x2F, tag: 0x10, body: body(1500))
        let end = makeFrame(type: 0x31, tag: 7, body: body(20))
        var acc = FrameAccumulator()
        XCTAssertEqual(acc.receive(long.prefix(244)) + acc.receive(end), [])
        XCTAssertFalse(acc.pending.isEmpty)
        XCTAssertEqual(acc.flush(), [.damage(Array(long.prefix(244))), .frame(end)])
        XCTAssertTrue(acc.pending.isEmpty)
        XCTAssertEqual(acc.flush(), [])
    }

    /// The shortest possible length and a length without room for the CRC32.
    func testLengthLimits() {
        func header(_ declared: UInt16) -> [UInt8] {
            let h: [UInt8] = [0xAA, 0x01] + Frame.le16Bytes(declared) + [0x01, 0x00]
            return h + Frame.le16Bytes(Frame.crc16Modbus(h))
        }
        let next = makeFrame(type: 0x2F, tag: 1, body: body(20))
        for declared: UInt16 in 0..<4 {
            var acc = FrameAccumulator()
            XCTAssertEqual(acc.receive(header(declared) + next), [.damage(header(declared)), .frame(next)])
        }
        var acc = FrameAccumulator()
        let empty = header(4) + Frame.le32Bytes(Frame.crc32([UInt8]()))
        XCTAssertEqual(acc.receive(empty), [.frame(empty)])
        XCTAssertEqual(acc.receive(header(8184)), [], "8192 bytes in total still fits")
        XCTAssertFalse(acc.pending.isEmpty)
    }

    // MARK: random streams, the same ones on every run

    private struct Dice: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 { // splitmix64
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    /// Payloads full of start bytes and of headers with a good CRC16.
    private func randomFrame(_ dice: inout Dice) -> [UInt8] {
        let size = Bool.random(using: &dice) ? 110 : Int.random(in: 0...1570, using: &dice)
        var body: [UInt8] = []
        while body.count < size {
            switch Int.random(in: 0..<20, using: &dice) {
            case 0: body += [0xAA, 0x01]
            case 1:
                let h: [UInt8] = [0xAA, 0x01] + Frame.le16Bytes(UInt16.random(in: 0...2000, using: &dice)) + [1, 0]
                body += h + Frame.le16Bytes(Frame.crc16Modbus(h))
            default: body += (0..<16).map { _ in UInt8.random(in: 0...255, using: &dice) }
            }
        }
        return makeFrame(type: 0x2F, tag: UInt8.random(in: 0...255, using: &dice), body: body)
    }

    private func frames(_ pieces: [FrameAccumulator.Piece]) -> [[UInt8]] {
        pieces.compactMap { if case .frame(let bytes) = $0 { return bytes } else { return nil } }
    }

    func testRandomSplitsLoseNothing() {
        var dice = Dice(state: 1)
        for _ in 0..<40 {
            let sent = (0..<10).map { _ in randomFrame(&dice) }
            var rest = sent.flatMap { $0 }[...]
            var acc = FrameAccumulator()
            var pieces: [FrameAccumulator.Piece] = []
            while !rest.isEmpty {
                let n = min(rest.count, Int.random(in: 1...244, using: &dice))
                pieces += acc.receive(rest.prefix(n))
                rest = rest.dropFirst(n)
            }
            XCTAssertEqual(pieces, sent.map { .frame($0) })
            XCTAssertTrue(acc.pending.isEmpty)
        }
    }

    func testDroppedFragmentsOnlyCostTheirOwnFrame() {
        var dice = Dice(state: 2)
        for round in 0..<80 {
            var acc = FrameAccumulator()
            var pieces: [FrameAccumulator.Piece] = []
            var arrived: [UInt8] = []
            var whole: [[UInt8]] = []
            for _ in 0..<12 {
                let frame = randomFrame(&dice)
                var lost = false
                for at in stride(from: 0, to: frame.count, by: 244) {
                    if Int.random(in: 0..<8, using: &dice) == 0 { lost = true; continue }
                    let fragment = frame[at..<min(at + 244, frame.count)]
                    arrived += fragment
                    pieces += acc.receive(fragment)
                }
                if !lost { whole.append(frame) }
            }
            pieces += acc.flush()
            XCTAssertEqual(frames(pieces), whole, "round \(round)")
            XCTAssertEqual(pieces.flatMap(\.bytes), arrived, "round \(round): every byte is accounted for")
        }
    }

    func testNoiseDoesNotCrashOrGrowTheBuffer() {
        var dice = Dice(state: 3)
        var acc = FrameAccumulator()
        for _ in 0..<400 {
            let noise = (0..<Int.random(in: 0...244, using: &dice)).map { _ -> UInt8 in
                Int.random(in: 0..<4, using: &dice) == 0 ? 0xAA : UInt8.random(in: 0...3, using: &dice)
            }
            _ = acc.receive(noise)
            XCTAssertLessThan(acc.pending.count, FrameAccumulator.maxFrameBytes)
        }
        _ = acc.flush()
        XCTAssertTrue(acc.pending.isEmpty)
    }

    /// The type byte is the ninth byte. Until it is there nothing can be said;
    /// from then on a record and a marker count as history, a live frame not.
    func testRemainderAtTheTypeByte() {
        for (type, expected) in [(0x2F, .mayHoldHistory), (0x31, .mayHoldHistory), (0x2B, .otherFrame)]
            as [(UInt8, FrameAccumulator.Remainder)] {
            let whole = makeTestFrame(payload: [type] + [UInt8](repeating: 0, count: 99)).raw
            var short = FrameAccumulator(), long = FrameAccumulator()
            _ = short.receive(whole.prefix(8))
            _ = long.receive(whole.prefix(9))
            XCTAssertEqual(short.remainder, .unclear)
            XCTAssertEqual(long.remainder, expected)
        }
    }

    /// The same unclear bytes are doubted once, new ones again.
    func testDoubtIsTakenOncePerArrival() {
        let live = makeTestFrame(payload: [0x2B] + [UInt8](repeating: 0x5A, count: 999)).raw
        let head = makeTestFrame(payload: [0x2F] + [UInt8](repeating: 0, count: 99)).raw.prefix(5)
        var accumulator = FrameAccumulator()
        _ = accumulator.receive(live.prefix(244))
        XCTAssertFalse(accumulator.takeDoubt())
        _ = accumulator.receive(head)
        XCTAssertTrue(accumulator.takeDoubt())
        XCTAssertFalse(accumulator.takeDoubt())
        _ = accumulator.receive([])
        XCTAssertFalse(accumulator.takeDoubt(), "nothing new arrived")
        _ = accumulator.receive(head)
        XCTAssertTrue(accumulator.takeDoubt())
    }
}
