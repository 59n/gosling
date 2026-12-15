import XCTest
@testable import Gosling

/// The real-time record (0x2F / 0x1a): the optical PPG burst. This file
/// carries the waveform tests, including the reconstruction of absolute
/// samples from base code + deltas, and the @27-vs-@78 heart-rate
/// resolution.
final class RealtimeRecordTests: XCTestCase {
    private func record(_ payload: [UInt8]) throws -> RealtimeRecord {
        let frame = makeTestFrame(payload: payload)
        guard case .realTime(let record)? = frame.dataPacket else {
            throw XCTSkip("not a real-time record")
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

    func testHeartRateByteAt78() throws {
        let record = try record(RealtimeTestBytes.payload(heartRate: 62))
        XCTAssertEqual(record.heartRate, 62)
        let zero = try self.record(RealtimeTestBytes.payload(heartRate: 0))
        XCTAssertNil(zero.heartRate)
    }

    func testUnpinnedBytesShipRaw() throws {
        let record = try record(RealtimeTestBytes.payload())
        // The per-burst-constant pair @19-20 plus @75/@79/@81/@82, in
        // frame order, nothing invented.
        XCTAssertEqual(record.undecodedTail, [0x7A, 0x34, 0x00, 0x00, 0x00, 0x00])
    }

    /// The golden burst-5 record: base 192,456, HR 60, and the 24 deltas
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
        XCTAssertEqual(record.heartRate, 60)
        XCTAssertEqual(record.ppgDeltas.count, 24)
        let samples = record.ppgSamples
        XCTAssertEqual(samples.count, 25)
        // The trough: the running sum bottoms out at -2591 counts
        // (delta index 15), so the waveform's minimum sample is fixed.
        XCTAssertEqual(samples.min(), 192_456 - 2591)
    }

    /// The golden burst-1 record proves the @19-20 pair is per-burst
    /// state: burst 1 carries 0x4000 where burst 5 carries 0x347A.
    func testGoldenFixtureBurst1ShowsPerBurstRawPair() throws {
        guard let fixture = try Fixture.bundledOrPrivate("overnight-realtime-ppg") else {
            throw XCTSkip("private capture not present")
        }
        let frames = fixture.events.compactMap(\.parsedFrame)
        guard case .realTime(let record)? = frames.last?.dataPacket else {
            return XCTFail("last fixture event is not a real-time record")
        }
        XCTAssertEqual(record.burstIndex, 1)
        XCTAssertEqual(record.ppgBaseCode, 364_286)
        XCTAssertEqual(record.heartRate, 62)
        XCTAssertEqual(record.ppgDeltas.first, 1080)
        XCTAssertEqual(Array(record.undecodedTail.prefix(2)), [0x00, 0x40],
                       "the raw pair differs from burst 5's 0x347A")
    }
}