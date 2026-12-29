import XCTest
@testable import Gosling

/// The real-time record (0x2F / 0x1a): the optical PPG burst. This file
/// carries the waveform tests, including the reconstruction of absolute
/// samples from base code + deltas, and the motion float at @75.
final class RealtimeRecordTests: XCTestCase {
    private func record(_ payload: [UInt8]) throws -> RealtimeRecord {
        let frame = makeTestFrame(payload: payload)
        guard case .realTime(let record)? = frame.dataPacket else {
            throw WrongShape(expected: "real-time record")
        }
        return record
    }

    func testDeltasAre24LittleEndianI16s() throws {
        let record = try record(RealtimeTestBytes.payload())
        XCTAssertEqual(record.ppgDeltas.count, 24)
        XCTAssertEqual(Array(record.ppgDeltas.prefix(4)), [460, 426, 440, 389])
        XCTAssertEqual(record.ppgDeltas[6], -942, "negative deltas decode signed")
    }

    func testBaseCodeIsTheAbsoluteOpticalCode() throws {
        let record = try record(RealtimeTestBytes.payload(baseCode: 364_286))
        XCTAssertEqual(record.ppgBaseCode, 364_286)
    }

    func testPpgSamplesReconstructTheWaveform() throws {
        let record = try record(RealtimeTestBytes.payload())
        let samples = record.ppgSamples
        XCTAssertEqual(samples.count, 25, "base code is sample 0, then one per delta")
        XCTAssertEqual(samples.first, 192_456)
        XCTAssertEqual(samples[1], 192_456 + 460)
        // The golden burst rises then falls: peak in the middle.
        let peak = samples.enumerated().max { $0.element < $1.element }!.offset
        XCTAssertGreaterThan(peak, 0)
        XCTAssertLessThan(peak, 24)
    }

    func testBurstIndexDecodes() throws {
        XCTAssertEqual(try record(RealtimeTestBytes.payload(burstIndex: 5)).burstIndex, 5)
        XCTAssertEqual(try record(RealtimeTestBytes.payload(burstIndex: 65)).burstIndex, 65,
                       "65 occurs: the index is not a 1...26 channel id")
    }

    func testMotionFloatAt75() throws {
        let record = try record(RealtimeTestBytes.payload(motion: [0x0A, 0xD7, 0x23, 0x3C]))
        // 0x0A 0xD7 0x23 0x3C LE is Float32 0.01, the historical
        // record's motion intensity for the same second.
        XCTAssertEqual(record.motionIntensity, 0.01, accuracy: 1e-6)
        let frame = makeTestFrame(payload: RealtimeTestBytes.payload(motion: [0x0A, 0xD7, 0x23, 0x3C]))
        let packet = try XCTUnwrap(DataPacket(frame: frame))
        XCTAssertNil(packet.heartRate, "byte 78 was motion, not heart rate")
        // The motion bytes sit past the deltas: the waveform is unchanged.
        let zeros = try self.record(RealtimeTestBytes.payload(motion: [0, 0, 0, 0]))
        XCTAssertEqual(record.ppgSamples, zeros.ppgSamples)
    }

    func testUnpinnedBytesShipRaw() throws {
        let record = try record(RealtimeTestBytes.payload())
        XCTAssertEqual(record.subsecond, 0x347A, "0.41 s in 32,768ths")
        // The sub-second stamp @19-20 plus @79/@81/@82, in
        // frame order, nothing invented. Bytes 75-78 are the motion
        // float and are decoded, not shipped raw.
        XCTAssertEqual(record.undecodedTail, [0x7A, 0x34, 0x00, 0x00, 0x00])
    }

    /// Every byte the decoder does not name is reachable, so an app that
    /// stores the parsed record loses nothing at the ack.
    func testEveryUnpinnedByteIsReachable() throws {
        var payload = RealtimeTestBytes.payload()
        for (offset, value) in [(10, 0xA0), (79, 0xA1), (80, 0xA2), (81, 0xA3), (82, 0xA4), (83, 0xA5)] {
            payload[offset - 8] = UInt8(value)
        }
        let record = try record(payload)
        XCTAssertEqual(record.unknownByte10, 0xA0)
        XCTAssertEqual(record.unknownByte80, 0xA2)
        XCTAssertEqual(record.unknownByte83, 0xA5)
        XCTAssertEqual(record.undecodedTail, [0x7A, 0x34, 0xA1, 0xA3, 0xA4], "the tail keeps its old shape")
    }

    /// The golden burst-5 record: base 192,456, and the 24 deltas
    /// that trace a full pulse (rise, fall to -942, recovery).
    func testGoldenFixtureBurst5() throws {
        guard let fixture = try Fixture.bundledOrPrivate("overnight-realtime-ppg") else {
            throw XCTSkip("private capture not present")
        }
        let frames = fixture.events.compactMap(\.parsedFrame)
        guard case .realTime(let record)? = frames.first?.dataPacket else {
            return XCTFail("first fixture event is not a real-time record")
        }
        XCTAssertEqual(record.recordIndex, 0x011A_05CB)
        XCTAssertEqual(record.unixTime, 1_797_262_500)
        XCTAssertEqual(record.burstIndex, 5)
        XCTAssertEqual(record.ppgBaseCode, 192_456)
        XCTAssertEqual(record.ppgDeltas.count, 24)
        let samples = record.ppgSamples
        XCTAssertEqual(samples.count, 25)
        // The trough: the running sum bottoms out at -2591 counts
        // (delta index 15), so the waveform's minimum sample is fixed.
        XCTAssertEqual(samples.min(), 192_456 - 2591)
    }

    /// The base code is signed. In our captures it drops below zero in 30 of
    /// 1,487 records (lowest -67,055), and the waveform runs on into those
    /// from the second before; read as unsigned it would jump to 4 billion.
    func testNegativeBaseCodeIsSigned() throws {
        var payload = RealtimeTestBytes.payload()
        payload.replaceSubrange(15..<19, with: [0x11, 0xFA, 0xFE, 0xFF])   // frame offset 23
        let record = try record(payload)
        XCTAssertEqual(record.ppgBaseCode, -67_055)
        XCTAssertEqual(record.ppgSamples.first, -67_055)
    }

    /// The golden burst-1 record: a different sub-second stamp (0x4000)
    /// from burst 5's 0x347A.
    func testGoldenFixtureBurst1() throws {
        guard let fixture = try Fixture.bundledOrPrivate("overnight-realtime-ppg") else {
            throw XCTSkip("private capture not present")
        }
        let frames = fixture.events.compactMap(\.parsedFrame)
        guard case .realTime(let record)? = frames.last?.dataPacket else {
            return XCTFail("last fixture event is not a real-time record")
        }
        XCTAssertEqual(record.burstIndex, 1)
        XCTAssertEqual(record.ppgBaseCode, 364_286)
        XCTAssertEqual(record.ppgDeltas.first, 1080)
        XCTAssertEqual(Array(record.undecodedTail.prefix(2)), [0x00, 0x40],
                       "the stamp differs from burst 5's 0x347A")
    }
}