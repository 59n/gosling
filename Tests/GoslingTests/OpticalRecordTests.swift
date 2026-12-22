import XCTest
@testable import Gosling

/// Synthetic raw optical record (marker 0x14, 2,140 bytes) payloads for
/// the OpticalRecord tests: a zeroed payload with each block's region
/// filled from a per-block spec. Payload index = frame offset minus 8;
/// ``makeTestFrame(payload:)`` adds the 8-byte header and the CRC32.
private enum OpticalTestBytes {
    /// The five block start offsets, as frame offsets.
    static let blockStarts = [26, 448, 870, 1292, 1714]

    /// One block's values to write into the payload.
    struct BlockSpec {
        var count: UInt8 = 0
        var ledA: UInt8 = 0
        var driveA: UInt16 = 0
        var ledB: UInt8 = 0
        var driveB: UInt16 = 0
        var detectorA: UInt8 = 0
        var rangeA: UInt32 = 0
        var offsetA: Int16 = 0
        var detectorB: UInt8 = 0
        var rangeB: UInt32 = 0
        var offsetB: Int16 = 0
        var samplesA: [Int32] = []
        var samplesB: [Int32] = []
    }

    /// A 2,128-byte optical payload (frame offsets 8..2135): the full
    /// 2,140-byte frame minus the 8-byte header and the 4-byte CRC32.
    static func payload(
        frameType: UInt8 = 0x2F,
        marker: UInt8 = 0x14,
        rateFlags: UInt8 = 0x81,
        recordIndex: UInt32 = 0x011A_045E,
        unixTime: UInt32 = 1_797_262_157,
        subsecond: UInt16 = 0,
        sampleRate: UInt8 = 25,
        blockSpecs: [BlockSpec] = []
    ) -> [UInt8] {
        var p = [UInt8](repeatElement(0, count: 2128))
        p[0] = frameType                                    // frame offset 8
        p[1] = marker                                       // frame offset 9
        p[10 - 8] = rateFlags                               // @10
        putOpticalLE32(&p, recordIndex, 11 - 8)
        putOpticalLE32(&p, unixTime, 15 - 8)
        putOpticalLE16(&p, subsecond, 19 - 8)
        p[23 - 8] = sampleRate                              // @23
        for (i, spec) in blockSpecs.enumerated() {
            putOpticalBlock(&p, at: blockStarts[i], spec)
        }
        return p
    }
}

/// Writes a little-endian u32 at a payload index.
private func putOpticalLE32(_ p: inout [UInt8], _ v: UInt32, _ index: Int) {
    for i in 0..<4 { p[index + i] = UInt8((v >> (8 * UInt32(i))) & 0xFF) }
}

/// Writes a little-endian u16 at a payload index.
private func putOpticalLE16(_ p: inout [UInt8], _ v: UInt16, _ index: Int) {
    p[index] = UInt8(v & 0xFF)
    p[index + 1] = UInt8(v >> 8)
}

/// Writes one block spec at a frame offset. Sample slots past the
/// counts stay zero, the way the strap zero-pads them.
private func putOpticalBlock(
    _ p: inout [UInt8], at start: Int, _ s: OpticalTestBytes.BlockSpec
) {
    let base = start - 8
    p[base] = s.count                                       // block [0]
    p[base + 1] = s.ledA                                    // A led
    putOpticalLE16(&p, s.driveA, base + 2)                  // A drive
    p[base + 4] = s.ledB                                    // B led
    putOpticalLE16(&p, s.driveB, base + 5)                  // B drive
    p[base + 7] = s.detectorA                               // A detector
    putOpticalLE32(&p, s.rangeA, base + 8)                  // A range
    putOpticalLE16(&p, UInt16(bitPattern: s.offsetA), base + 12)   // A offset
    p[base + 14] = s.detectorB                              // B detector
    putOpticalLE32(&p, s.rangeB, base + 15)                 // B range
    putOpticalLE16(&p, UInt16(bitPattern: s.offsetB), base + 19)   // B offset
    for (i, v) in s.samplesA.prefix(50).enumerated() {
        putOpticalLE32(&p, UInt32(bitPattern: v), base + 21 + 4 * i)
    }
    for (i, v) in s.samplesB.prefix(50).enumerated() {
        putOpticalLE32(&p, UInt32(bitPattern: v), base + 221 + 4 * i)
    }
}

/// The raw optical record (marker 0x14, 2,140 bytes): five blocks of
/// two channels with up to 50 samples each. Synthetic payloads only;
/// no capture of this shape is in the fixtures.
final class OpticalRecordTests: XCTestCase {
    func testFullDecodeLandsEveryField() throws {
        // Counts [25, 0, 0, 25, 25]. Block 0 carries distinct
        // configuration values, negative samples and a negative offset;
        // its A slot also holds 25 sentinel values past the count that
        // must be dropped. Block 4 is checked too, to pin the last
        // block's start offset.
        let b0 = OpticalTestBytes.BlockSpec(
            count: 25,
            ledA: 0x11, driveA: 1_000,
            ledB: 0x22, driveB: 2_000,
            detectorA: 0xA5, rangeA: 40_000, offsetA: -1_234,
            detectorB: 0x5A, rangeB: 80_000, offsetB: 567,
            samplesA: (-12...12).map { Int32($0) }
                + [Int32](repeatElement(999_999, count: 25)),
            samplesB: (0..<25).map { Int32(100 + $0) })
        let b4 = OpticalTestBytes.BlockSpec(
            count: 25,
            ledA: 0x33, driveA: 3_000,
            ledB: 0x44, driveB: 4_000,
            detectorA: 0xC3, rangeA: 12_000, offsetA: -7,
            detectorB: 0x3C, rangeB: 24_000, offsetB: 9,
            samplesA: (0..<25).map { Int32($0 * 3) })
        let payload = OpticalTestBytes.payload(
            rateFlags: 0x81,
            recordIndex: 0x011A_045E,
            unixTime: 1_797_262_157,
            subsecond: 21_626,
            sampleRate: 25,
            blockSpecs: [
                b0,
                OpticalTestBytes.BlockSpec(),
                OpticalTestBytes.BlockSpec(),
                OpticalTestBytes.BlockSpec(count: 25),
                b4,
            ])
        let record = try XCTUnwrap(OpticalRecord(frame: makeTestFrame(payload: payload)))
        // The head.
        XCTAssertEqual(record.rateFlags, 0x81)
        XCTAssertEqual(record.recordIndex, 0x011A_045E)
        XCTAssertEqual(record.unixTime, 1_797_262_157)
        XCTAssertEqual(record.subsecond, 21_626)
        XCTAssertEqual(record.sampleRate, 25)
        // The five blocks, in frame order.
        XCTAssertEqual(record.blocks.count, 5)
        XCTAssertEqual(record.blocks.map(\.sampleCount), [25, 0, 0, 25, 25])
        // Block 0, channel A: every field where the layout says.
        XCTAssertEqual(record.blocks[0].a.led, 0x11)
        XCTAssertEqual(record.blocks[0].a.drive, 1_000)
        XCTAssertEqual(record.blocks[0].a.detector, 0xA5)
        XCTAssertEqual(record.blocks[0].a.range, 40_000)
        XCTAssertEqual(record.blocks[0].a.offset, -1_234)
        // Block 0, channel B.
        XCTAssertEqual(record.blocks[0].b.led, 0x22)
        XCTAssertEqual(record.blocks[0].b.drive, 2_000)
        XCTAssertEqual(record.blocks[0].b.detector, 0x5A)
        XCTAssertEqual(record.blocks[0].b.range, 80_000)
        XCTAssertEqual(record.blocks[0].b.offset, 567)
        // Samples: only the first count slots, padding dropped.
        XCTAssertEqual(record.blocks[0].a.samples, (-12...12).map { Int32($0) })
        XCTAssertEqual(record.blocks[0].b.samples, (0..<25).map { Int32(100 + $0) })
        XCTAssertEqual(record.blocks[1].a.samples.count, 0)
        XCTAssertEqual(record.blocks[1].b.samples.count, 0)
        XCTAssertEqual(record.blocks[2].a.samples.count, 0)
        XCTAssertEqual(record.blocks[3].a.samples.count, 25)
        XCTAssertEqual(record.blocks[4].a.samples, (0..<25).map { Int32($0 * 3) })
        // Block 4's configuration, to pin the last block's start offset.
        XCTAssertEqual(record.blocks[4].a.led, 0x33)
        XCTAssertEqual(record.blocks[4].a.drive, 3_000)
        XCTAssertEqual(record.blocks[4].b.drive, 4_000)
        XCTAssertEqual(record.blocks[4].b.offset, 9)
    }

    func testIsDarkNeedsSamplesAndBothDrivesZero() throws {
        // Block 3 claims 25 samples with both drives zero: dark.
        // Block 0 has drives: not dark. An empty block (count 0) is not
        // dark, however its drives look.
        let payload = OpticalTestBytes.payload(blockSpecs: [
            OpticalTestBytes.BlockSpec(count: 25, ledA: 1, driveA: 1_000, driveB: 2_000),
            OpticalTestBytes.BlockSpec(),
            OpticalTestBytes.BlockSpec(),
            OpticalTestBytes.BlockSpec(count: 25),
            OpticalTestBytes.BlockSpec(),
        ])
        let record = try XCTUnwrap(OpticalRecord(frame: makeTestFrame(payload: payload)))
        XCTAssertTrue(record.blocks[3].isDark)
        XCTAssertFalse(record.blocks[0].isDark)
        XCTAssertFalse(record.blocks[1].isDark)
        XCTAssertFalse(record.blocks[2].isDark)
        XCTAssertFalse(record.blocks[4].isDark)
    }

    func testSampleCountBoundary() throws {
        // 50 is the ceiling: it decodes 50 samples. 51 rejects the
        // whole record.
        let fifty = OpticalTestBytes.BlockSpec(
            count: 50,
            samplesA: (0..<50).map { Int32($0 - 25) })
        let record = try XCTUnwrap(OpticalRecord(
            frame: makeTestFrame(payload: OpticalTestBytes.payload(blockSpecs: [fifty]))))
        XCTAssertEqual(record.blocks[0].sampleCount, 50)
        XCTAssertEqual(record.blocks[0].a.samples.count, 50)
        XCTAssertEqual(record.blocks[0].a.samples.first, -25)
        XCTAssertEqual(record.blocks[0].a.samples.last, 24)

        let fiftyOne = OpticalTestBytes.BlockSpec(
            count: 51,
            samplesA: [Int32](repeatElement(1, count: 50)))
        XCTAssertNil(OpticalRecord(frame: makeTestFrame(
            payload: OpticalTestBytes.payload(blockSpecs: [fiftyOne]))))
    }

    func testWrongMarkerAndShortFrameReturnNil() throws {
        // Marker 0x12 is the historical record's, not this shape.
        XCTAssertNil(OpticalRecord(frame: makeTestFrame(
            payload: OpticalTestBytes.payload(marker: 0x12))))
        // A frame shorter than 2,140 bytes cannot hold the shape.
        var p = OpticalTestBytes.payload()
        p.removeSubrange(2_000..<p.count)
        XCTAssertNil(OpticalRecord(frame: makeTestFrame(payload: p)))
    }

    func testDataPacketStaysNilForMarker14() throws {
        // Marker 0x14 is not a DataPacket shape: the frame stays a data
        // frame that HistorySync hands over as unparsedRecord.
        let frame = makeTestFrame(payload: OpticalTestBytes.payload())
        XCTAssertEqual(frame.kind, .data)
        XCTAssertNil(frame.dataPacket)
    }
}
