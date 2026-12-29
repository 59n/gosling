import XCTest
@testable import Gosling

/// The ack lets the strap free a burst, so every byte of a stored record has
/// to reach the app, whether Gosling knows its meaning or not. The bytes that
/// go in are compared with the bytes that come out of a history sync, so the
/// test does not depend on how any record is decoded.
@MainActor
final class StoredRecordBytesTests: XCTestCase {
    /// One payload of every record Gosling has a type for, with its size in
    /// real captures as a frame.
    private var shapes: [(name: String, payload: [UInt8], frameSize: Int)] {
        var optical = [UInt8](repeating: 0, count: 2128)
        optical[0] = 0x2F
        optical[1] = 0x14
        return [
            ("0x10 raw ECG", RawEcgTestBytes.payload(), 1584),
            ("0x11 filtered ECG", PublishedTestBytes.filteredEcgPayload(), 240),
            ("0x12 historical", HistoricalTestBytes.payload(), 124),
            ("0x14 raw optical", optical, 2140),
            ("0x16 revision 22", PublishedTestBytes.revision22Payload(), 188),
            ("0x1a optical waveform", RealtimeTestBytes.payload(), 88),
        ]
    }

    /// Sends one stored record through a history sync and returns what the
    /// app gets: the bytes, and the packet if it was decoded.
    private func receive(_ frame: Frame) -> (bytes: [UInt8], packet: DataPacket?)? {
        let session = HistorySync(send: { _, _ in })
        var received: [(bytes: [UInt8], packet: DataPacket?)] = []
        session.onEvent = { event in
            switch event {
            case .record(let packet): received.append((packet.rawFrame, packet))
            case .unparsedRecord(let frame): received.append((frame.raw, nil))
            default: break
            }
        }
        session.take(makeTestFrame(payload: [0x31, 0x06, 0x01, 0x06, 0x1d, 0x6b, 0x47]))
        session.take(frame)
        return received.count == 1 ? received[0] : nil
    }

    /// Flips every bit of the payload behind the type byte. One frame carries
    /// flips 16 bytes apart: the bytes are compared one by one, so each flip
    /// is still checked by itself, and the checksums take seconds, not minutes.
    /// The marker byte goes alone, since it changes the shape.
    func testEveryBitOfEveryStoredRecordReachesTheApp() throws {
        for shape in shapes {
            let frame = makeTestFrame(payload: shape.payload)
            XCTAssertEqual(frame.raw.count, shape.frameSize, shape.name)
            let original = try XCTUnwrap(receive(frame), shape.name)
            XCTAssertEqual(original.bytes, frame.raw, shape.name)
            let groups = [[1]] + (2..<18).map { Array(stride(from: $0, to: shape.payload.count, by: 16)) }
            for group in groups {
                for bit in 0..<8 {
                    var payload = shape.payload
                    for index in group { payload[index] ^= 1 << bit }
                    let flipped = makeTestFrame(payload: payload)
                    let got = try XCTUnwrap(receive(flipped), shape.name)
                    XCTAssertEqual(got.bytes, flipped.raw, "\(shape.name): bit \(bit) of payload bytes \(group)")
                    if let packet = got.packet {
                        XCTAssertNotEqual(packet, original.packet, "\(shape.name): bit \(bit) of payload bytes \(group)")
                    }
                }
            }
        }
    }

    /// A newer firmware may send a longer record. The bytes behind the known
    /// layout are kept too.
    func testExtraBytesOfLongerRecordsReachTheApp() throws {
        for shape in shapes {
            let frame = makeTestFrame(payload: shape.payload + [1, 2, 3, 4])
            XCTAssertEqual(try XCTUnwrap(receive(frame), shape.name).bytes, frame.raw, shape.name)
        }
    }

    /// The optical record is not a ``DataPacket``: the app decodes it itself.
    func testTheOpticalRecordKeepsItsFrame() throws {
        let frame = makeTestFrame(payload: shapes[3].payload + [1, 2, 3, 4])
        XCTAssertEqual(try XCTUnwrap(OpticalRecord(frame: frame)).rawFrame, frame.raw)
    }

    /// The bit patterns counted in the Dec 15 finger capture: in 486 of its
    /// 490 filled samples the upper 6 bits hold one of three values, and in
    /// the padding none. They are not part of the sample.
    func testRawEcgFlagBitsStayReadable() throws {
        var payload = RawEcgTestBytes.payload(samples: [Int32](repeating: -2, count: 245))
        for (sample, flags) in [0b100000, 0b110000, 0b010000].enumerated() {
            payload[0x22 - 8 + 3 * sample] |= UInt8(flags) << 2
        }
        let record = try XCTUnwrap(RawEcgRecord(frame: makeTestFrame(payload: payload)))
        XCTAssertEqual((0..<4).map { record.rawFrame[0x22 + 3 * $0] >> 2 }, [0b100000, 0b110000, 0b010000, 0])
        XCTAssertEqual(Array(record.samples[0..<4]), [-2, -2, -2, -2])
    }

    /// The same count on the capture itself.
    func testRawEcgFlagBitsInTheFingerCapture() throws {
        guard let fixture = try Fixture.bundledOrPrivate("ecg-finger3") else {
            throw XCTSkip("private capture not present")
        }
        var filled: [UInt8: Int] = [:]
        var padding: [UInt8: Int] = [:]
        for event in fixture.events {
            guard case .rawEcg(let record)? = event.parsedFrame?.dataPacket else { continue }
            for i in 0..<500 {
                let flags = record.rawFrame[0x22 + 3 * i] >> 2
                if i < Int(record.sampleCount) { filled[flags, default: 0] += 1 } else { padding[flags, default: 0] += 1 }
            }
        }
        XCTAssertEqual(filled, [0b100000: 306, 0b110000: 176, 0b010000: 4, 0: 4])
        XCTAssertEqual(padding, [0: 1010])
    }
}
