import XCTest
@testable import Gosling

/// The raw-ECG record (marker 0x10, 1584 bytes): golden bytes from the
/// Dec 15 finger-on capture (private fixture `ecg-finger3`), plus the synthetic shapes that pin the 18-bit sample
/// packing and the wire fragmentation.
final class RawEcgRecordTests: XCTestCase {
    // MARK: - Golden frames from the finger capture

    /// The rx frames in the ecg-finger3 fixture, in capture order.
    /// Skipped when the private capture is not present.
    private func goldenFrames() throws -> [Frame] {
        guard let fixture = try Fixture.bundledOrPrivate("ecg-finger3") else {
            throw XCTSkip("private capture not present")
        }
        return fixture.events.compactMap { event in
            guard event.direction == .rx, let frame = event.parsedFrame else {
                return nil
            }
            return frame
        }
    }

    func testGoldenZeroFrameDecodesHeadAndEmptySamples() throws {
        // The stream's first 0x10 frame: head fully populated, sample
        // region still zero (the AFE buffer had not filled yet).
        let frames = try goldenFrames()
        let frame = try XCTUnwrap(frames.first { $0.raw[9] == 0x10 })
        guard case .rawEcg(let record)? = frame.dataPacket else {
            return XCTFail("expected .rawEcg, got \(String(describing: frame.dataPacket))")
        }
        XCTAssertEqual(record.frameType, 0x2F)
        XCTAssertEqual(record.subCommand, 0x83)
        XCTAssertEqual(record.sequence, 4_006_905)
        XCTAssertEqual(record.unixTime, 1_797_300_084)      // 15 Dec 2026 02:01 UTC
        XCTAssertEqual(record.subsecond, 21_626)            // same second's historical record carries it too
        XCTAssertEqual(record.statusBytes, [UInt8](repeatElement(0, count: 9)))
        XCTAssertEqual(record.sampleCount, 0)
        XCTAssertEqual(record.samples.count, 500)
        XCTAssertTrue(record.samples.allSatisfy { $0 == 0 })
        XCTAssertTrue(record.filledSamples.isEmpty)
        XCTAssertEqual(record.undecodedTail.count, 46)      // 0x5fe..0x62b
        XCTAssertTrue(record.undecodedTail.allSatisfy { $0 == 0 })
    }

    func testGoldenContentFrameDecodesWaveform() throws {
        // The capture's first content frame: 245 samples of real AFE
        // data (mid-buffer catch), zero padding past the count.
        let frames = try goldenFrames()
        let frame = try XCTUnwrap(frames.first {
            $0.raw[9] == 0x10 && RawEcgRecord(frame: $0)?.sampleCount == 245
        })
        guard case .rawEcg(let record)? = frame.dataPacket else {
            return XCTFail("expected .rawEcg")
        }
        XCTAssertEqual(record.sequence, 4_006_961)
        XCTAssertEqual(record.subCommand, 0x83)
        XCTAssertEqual(record.sampleCount, 245)
        XCTAssertEqual(Array(record.filledSamples.prefix(5)), [20591, 76328, 88115, 88159, 86061])
        // Zero padding past the count: samples 245..499 are zero.
        XCTAssertTrue(record.samples.suffix(500 - 245).allSatisfy { $0 == 0 })
        // The electrode-contact tail stays raw, first byte its entry count.
        XCTAssertEqual(record.undecodedTail.count, 46)
        XCTAssertEqual(record.undecodedTail.first, 0x0a)
    }

    // MARK: - Fragmentation

    func testWireFragmentationReassemblesToGoldenFrame() throws {
        // The strap splits the 1584-byte frame into 6x244-byte
        // notifications plus a 120-byte tail. Feed those exact splits
        // through FrameAccumulator: it must rebuild the golden frame.
        let frames = try goldenFrames()
        let golden = try XCTUnwrap(frames.first {
            $0.raw[9] == 0x10 && RawEcgRecord(frame: $0)?.sampleCount == 245
        })
        var accumulator = FrameAccumulator()
        var emitted: [Frame] = []
        var rest = Array(golden.raw)
        while !rest.isEmpty {
            let n = min(244, rest.count)
            let chunk = Array(rest.prefix(n))
            rest.removeFirst(n)
            for bytes in accumulator.consume(chunk) {
                emitted.append(Frame(bytes)!)
            }
        }
        XCTAssertEqual(emitted.count, 1)
        XCTAssertEqual(emitted.first?.raw, golden.raw)
        guard case .rawEcg? = emitted.first?.dataPacket else {
            return XCTFail("reassembled frame did not decode as raw ECG")
        }
    }

    // MARK: - Synthetic shapes

    func testEighteenBitSamplesSignExtend() throws {
        // 18-bit signed: bit 17 is the sign. -1 packs as 3F FF FF and
        // decodes back to -1; full scale is +-131071.
        let payload = RawEcgTestBytes.payload(
            sampleCount: 3,
            samples: [-1, 131_071, -131_072])
        guard case .rawEcg(let record)? = makeTestFrame(payload: payload).dataPacket else {
            return XCTFail("expected .rawEcg")
        }
        XCTAssertEqual(record.samples.prefix(3), [-1, 131_071, -131_072])
        XCTAssertEqual(record.filledSamples, [-1, 131_071, -131_072])
    }

    func testSampleCountClampsFilledSamples() throws {
        let payload = RawEcgTestBytes.payload(
            sampleCount: 2,
            samples: [11, 22, 33, 44])
        guard case .rawEcg(let record)? = makeTestFrame(payload: payload).dataPacket else {
            return XCTFail("expected .rawEcg")
        }
        XCTAssertEqual(record.sampleCount, 2)
        XCTAssertEqual(record.filledSamples, [11, 22])
        XCTAssertEqual(record.samples.count, 500)           // all 500 decode, padding included
    }

    /// A shorter frame would have its CRC32 read as samples or as the count,
    /// so it does not decode; a history sync hands it over raw instead.
    func testShortFrameIsNotDecoded() throws {
        let full = RawEcgTestBytes.payload()
        for cut in [0x1A, 0x30, full.count - 4, full.count - 1] {
            let frame = makeTestFrame(payload: Array(full.prefix(cut)), align: false)
            XCTAssertNil(RawEcgRecord(frame: frame), "\(frame.raw.count) bytes")
            XCTAssertNil(frame.dataPacket)
        }
        let whole = makeTestFrame(payload: full, align: false)
        XCTAssertEqual(whole.raw.count, 1584)
        XCTAssertNotNil(RawEcgRecord(frame: whole))
    }

    func testQualityAndContactFlagAreSeparateBytes() throws {
        // Grade 3 at 0x15, flags 0x0A at 0x16: running, with contact.
        let held = try XCTUnwrap(RawEcgRecord(frame: makeTestFrame(
            payload: RawEcgTestBytes.payload(statusFlags: 0x0A03))))
        XCTAssertEqual(held.signalQualityRaw, 3)
        XCTAssertEqual(held.flags, 0x0A)
        XCTAssertTrue(held.electrodeContact)
        let released = try XCTUnwrap(RawEcgRecord(frame: makeTestFrame(
            payload: RawEcgTestBytes.payload(statusFlags: 0x0200))))
        XCTAssertFalse(released.electrodeContact)
    }

    @available(*, deprecated)
    func testStatusFlagsStillJoinsTheTwoBytes() throws {
        let record = try XCTUnwrap(RawEcgRecord(frame: makeTestFrame(
            payload: RawEcgTestBytes.payload(statusFlags: 0x0A03))))
        XCTAssertEqual(record.statusFlags, 0x0A03)
    }

    func testDataPacketDispatchesMarkerTen() throws {
        let frame = makeTestFrame(payload: RawEcgTestBytes.payload())
        guard case .rawEcg = frame.dataPacket else {
            return XCTFail("marker 0x10 must dispatch to .rawEcg")
        }
    }

    func testAccessorsReachSequenceAndUnixTime() throws {
        let frame = makeTestFrame(payload: RawEcgTestBytes.payload(
            sequence: 77, unixTime: 1_797_300_084))
        let packet = try XCTUnwrap(frame.dataPacket)
        XCTAssertEqual(packet.recordIndex, 77)
        XCTAssertEqual(packet.unixTime, 1_797_300_084)
        XCTAssertNil(packet.heartRate)
    }
}