import XCTest
@testable import Gosling

final class RealtimeRawSampleTests: XCTestCase {
    /// Builds a type-0x2B push frame with correct CRCs, strap -> app routing.
    private func makeRawFrame(payload: [UInt8]) -> Frame? {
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

    /// A revision-17 inner record: type + revision + header + samples.
    /// Offsets follow the attested R17 layout (fixed fields inner[0...25],
    /// samples i16-LE from inner[26]).
    private func r17Payload(averageHR: UInt8 = 62,
                            liveHR: UInt8 = 55,
                            variability: UInt16 = 1234,
                            samples: [Int16] = [1, -2, 300, -300, 0x7FFF, -0x8000]) -> [UInt8] {
        var inner: [UInt8] = []
        func u8(_ v: UInt8) { inner.append(v) }
        func u16(_ v: UInt16) { inner.append(UInt8(v & 0xFF)); inner.append(UInt8(v >> 8)) }
        func u32(_ v: UInt32) {
            for i in 0..<4 { inner.append(UInt8((v >> (8 * UInt32(i))) & 0xFF)) }
        }
        u8(0x2B)          // [0] type
        u8(17)            // [1] revision
        u8(0x00)          // [2] header secondary
        u32(0xDEADBEEF)   // [3-6] sequence
        u32(1_734_217_200) // [7-10] strap seconds
        u16(55)           // [11-12] subseconds
        u8(2)             // [13] signal quality
        u8(0)             // [14] flags
        u8(0)             // [15] arrhythmia check result
        u8(0)             // [16] classifier state
        u8(0)             // [17] progress
        u8(0)             // [18] unreadable mask
        u8(averageHR)     // [19]
        u8(liveHR)        // [20]
        u16(variability)  // [21-22]
        u8(0)             // [23] reserved
        u16(UInt16(samples.count)) // [24-25] sample count
        for s in samples { u16(UInt16(bitPattern: s)) }
        return inner
    }

    func testParsesAttestedR17Record() throws {
        let payload = r17Payload(samples: [1, -2, 300, -300, 0x7FFF, -0x8000])
        let frame = try XCTUnwrap(makeRawFrame(payload: payload))
        XCTAssertEqual(frame.kind, .realtimeRawData)
        let sample = try XCTUnwrap(RealtimeRawSample(frame: frame))
        XCTAssertEqual(sample.revision, 17)
        XCTAssertEqual(sample.sequence, 0xDEADBEEF)
        XCTAssertEqual(sample.strapSeconds, 1_734_217_200)
        XCTAssertEqual(sample.signalQualityRaw, 2)
        XCTAssertEqual(sample.averageHR, 62)
        XCTAssertEqual(sample.liveHR, 55)
        XCTAssertEqual(sample.variability, 1234)
        XCTAssertEqual(sample.samples, [1, -2, 300, -300, 0x7FFF, -0x8000])
    }

    func testVariabilityUnavailableIsNil() throws {
        let frame = try XCTUnwrap(makeRawFrame(payload: r17Payload(variability: 0xFFFF)))
        XCTAssertNil(RealtimeRawSample(frame: frame)?.variability)
    }

    func testRevision21LeavesEcgFieldsUnset() throws {
        // A revision-21 record: the six IMU arrays make the R17 heart-rate
        // offsets land inside accelerometer data, so nothing is read from
        // them. The slots below hold plausible-looking values (209 bpm,
        // variability 465, sample count 16) that must not surface.
        var inner: [UInt8] = []
        func u8(_ v: UInt8) { inner.append(v) }
        func u16(_ v: UInt16) { inner.append(UInt8(v & 0xFF)); inner.append(UInt8(v >> 8)) }
        func u32(_ v: UInt32) {
            for i in 0..<4 { inner.append(UInt8((v >> (8 * UInt32(i))) & 0xFF)) }
        }
        u8(0x2B)              // [0] type
        u8(21)                // [1] revision
        u8(0x00)              // [2] header secondary
        u32(0xDEADBEEF)       // [3-6] sequence
        u32(1_734_217_200)    // [7-10] strap seconds
        u16(55)               // [11-12] subseconds
        u8(2)                 // [13] signal quality
        for _ in 0..<5 { u8(0) } // [14-18] flags and the rest of the header
        u8(0x40)              // [19] R17 averageHR slot: IMU data on rev 21
        u8(0xD1)              // [20] R17 liveHR slot (0xD1 = 209)
        u8(0xD1)              // [21] R17 variability slot, low byte
        u8(0x01)              // [22] R17 variability slot, high byte
        u8(0)                 // [23] reserved
        u8(0x10)              // [24] R17 sample count slot, low byte (16)
        u8(0x00)              // [25] R17 sample count slot, high byte
        while inner.count < 60 { u8(0) } // pad to at least a full record
        let payload = inner
        let frame = try XCTUnwrap(makeRawFrame(payload: payload))
        let sample = try XCTUnwrap(RealtimeRawSample(frame: frame))
        XCTAssertEqual(sample.revision, 21)
        XCTAssertNil(sample.liveHR)
        XCTAssertNil(sample.averageHR)
        XCTAssertNil(sample.variability)
        XCTAssertEqual(sample.samples, [])
        XCTAssertEqual(sample.sequence, 0xDEADBEEF)
        XCTAssertEqual(sample.strapSeconds, 1_734_217_200)
        XCTAssertEqual(sample.signalQualityRaw, 2)
        // params is the inner record from the type byte to before the CRC,
        // which is exactly the payload this test built.
        XCTAssertEqual(sample.params, payload)
    }

    func testZeroHRMeansNoReading() throws {
        // 0 is "warming up", never a plausible bpm.
        let frame = try XCTUnwrap(makeRawFrame(payload: r17Payload(averageHR: 0, liveHR: 0)))
        let sample = try XCTUnwrap(RealtimeRawSample(frame: frame))
        XCTAssertNil(sample.averageHR)
        XCTAssertNil(sample.liveHR)
    }

    func testWrongKindIsRejected() throws {
        // A type-0x28 frame must not parse as a raw record.
        let payload: [UInt8] = [0x28, 0x00, 0x01, 0x02, 0x03, 0x48]
        let frame = try XCTUnwrap(makeRawFrame(payload: payload))
        XCTAssertNil(RealtimeRawSample(frame: frame))
    }

    func testTruncatedHeaderIsRejected() throws {
        // Fixed fields need inner[0...25]; 20 bytes is not enough.
        let frame = try XCTUnwrap(makeRawFrame(payload: Array(r17Payload().prefix(20))))
        XCTAssertNil(RealtimeRawSample(frame: frame))
    }

    func testTruncatedSampleBlockYieldsWhatFits() throws {
        // Declares 100 samples but only 3 fit before the record ends: the
        // parser keeps the 3 that are present and stops.
        var payload = r17Payload(samples: Array(repeating: Int16(7), count: 100))
        payload.replaceSubrange(24..<26, with: [100, 0]) // count = 100
        payload.removeSubrange(26 + 6..<payload.count)    // keep 3 samples
        let frame = try XCTUnwrap(makeRawFrame(payload: payload))
        let sample = try XCTUnwrap(RealtimeRawSample(frame: frame))
        XCTAssertEqual(sample.samples, [7, 7, 7])
    }

    func testFrameAccessorRoutesRawRecords() throws {
        let frame = try XCTUnwrap(makeRawFrame(payload: r17Payload()))
        XCTAssertNotNil(frame.realtimeRawSample)
        XCTAssertNil(frame.realtimeSample) // not a 0x28 push
    }
}