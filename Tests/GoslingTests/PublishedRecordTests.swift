import XCTest
@testable import Gosling

/// The optional filtered-ECG (marker 0x11) and revision-22 (marker 0x16)
/// records. Marker 0x16 has golden bytes in fixture
/// `r22-records-20261215` (the first three of 309 frames); the layouts
/// stay pinned by the synthetic tests below.
final class PublishedRecordTests: XCTestCase {
    /// The drain capture's first three marker-0x16 frames: the head
    /// layout attested on the wire. headWordA counts records (+1 each),
    /// headWordB is unix seconds (+1s each), both CRCs verified by the
    /// frame parse itself.
    func testGoldenRevision22FramesFromDrainCapture() throws {
        let fixture = try Fixture.bundled("r22-records-20261215")
        let frames: [Frame] = fixture.events.compactMap { event in
            guard event.direction == .rx else { return nil }
            return event.parsedFrame
        }
        XCTAssertEqual(frames.count, 3)
        for (i, frame) in frames.enumerated() {
            XCTAssertEqual(frame.raw.count, 188, "an R22 frame is 188 bytes")
            let record = try XCTUnwrap(PublishedRecord(frame: frame),
                                       "frame \(i) must parse as a published record")
            XCTAssertEqual(record.marker, .revision22)
            XCTAssertEqual(record.frameType, 0x2F)
            XCTAssertEqual(record.subCommand, 0x80)
            XCTAssertEqual(record.headWordA, 18_530_947 + UInt32(i),
                           "head word A is the per-record counter, +1 each")
            XCTAssertEqual(record.headWordB, 1_797_341_352 + UInt32(i),
                           "head word B is unix seconds, +1s each")
            if i == 0 {
                XCTAssertEqual(record.headWordB, 1_797_341_352,
                               "the first record's timestamp is Dec 15 2026 13:29:12 UTC")
            }
            XCTAssertEqual(record.headWordC, 0x0E14, "constant across the capture")
            XCTAssertEqual(record.subsecond, 3604, "0.11 s in 32,768ths")
            // Gravity repeats the historical record's; a worn strap reads ~1 g.
            let g = try XCTUnwrap(record.gravity)
            XCTAssertEqual((g.x * g.x + g.y * g.y + g.z * g.z).squareRoot(), 1, accuracy: 0.12)
            XCTAssertTrue((0.006...0.336).contains(try XCTUnwrap(record.motionIntensity)))
            // The light setting, checked against another record: 1792 is one
            // of the three settings matched to the LED drive in the raw
            // optical records of 2026-12-29 (drive 1400, offset 0).
            XCTAssertEqual(record.lightSetting, 1792)
            XCTAssertNil(record.statusBlock)
            XCTAssertEqual(record.blob.count, 163, "the blob is the raw 0x15..0xb7 copy")
        }
    }
    func testGoldenFilteredEcgFrameFromFingerCapture() throws {
        guard let fixture = try Fixture.bundledOrPrivate("ecg-finger3") else {
            throw XCTSkip("private capture not present")
        }
        let frames: [Frame] = fixture.events.compactMap { event in
            guard event.direction == .rx else { return nil }
            return event.parsedFrame
        }
        let frame = try XCTUnwrap(frames.first { $0.raw[9] == 0x11 })
        guard case .published(let record)? = frame.dataPacket else {
            return XCTFail("expected .published, got \(String(describing: frame.dataPacket))")
        }
        XCTAssertEqual(record.marker, .filteredEcg)
        XCTAssertEqual(record.frameType, 0x2F)
        XCTAssertEqual(record.subCommand, 0x80)
        XCTAssertEqual(record.headWordA, 4_006_905)         // sequence counter, +1/frame
        XCTAssertEqual(record.headWordB, 1_797_300_084)     // unix seconds
        let status = try XCTUnwrap(record.statusBlock)
        XCTAssertEqual(status.flags, 0)
        XCTAssertEqual(status.bytes, [UInt8](repeatElement(0, count: 9)))
        XCTAssertEqual(status.leadingWord, 0)
        XCTAssertEqual(record.filteredEcgSamples?.allSatisfy { $0 == 0 }, true)
    }

    func testFilteredEcgMarkerDecodesHeadAndStatusBlock() throws {
        let frame = makeTestFrame(payload: PublishedTestBytes.filteredEcgPayload(
            subCommand: 3,
            headWordA: 0x011A_0700,
            headWordB: 1_797_262_800,
            statusFlags: 0xBEEF,
            statusBytes: (0..<9).map { UInt8(0x10 + $0) },
            leadingWord: 0x1234))
        guard let packet = frame.dataPacket else { return XCTFail("no dataPacket") }
        guard case .published(let record) = packet else {
            return XCTFail("expected .published, got \(packet)")
        }
        XCTAssertEqual(record.marker, .filteredEcg)
        XCTAssertEqual(record.frameType, 0x2F)
        XCTAssertEqual(record.subCommand, 3)
        XCTAssertEqual(record.headWordA, 0x011A_0700)
        XCTAssertEqual(record.headWordB, 1_797_262_800)
        let status = try XCTUnwrap(record.statusBlock)
        XCTAssertEqual(status.flags, 0xBEEF)
        XCTAssertEqual(status.bytes, (0..<9).map { UInt8(0x10 + $0) })
        XCTAssertEqual(status.leadingWord, 0x1234)
    }

    func testFilteredEcgSamplesAre100Int16s() throws {
        let samples = (0..<100).map { Int16($0 * 3 - 150) }
        let frame = makeTestFrame(payload: PublishedTestBytes.filteredEcgPayload(samples: samples))
        let record = try XCTUnwrap(PublishedRecord(frame: frame))
        XCTAssertEqual(record.filteredEcgSamples, samples)
        XCTAssertEqual(record.blob.count, 200)
        XCTAssertNil(record.lightSetting, "revision 22 only")
        XCTAssertNotNil(record.statusBlock)
    }

    func testRevision22MarkerDecodesBlob() throws {
        let blob = (0..<163).map { UInt8($0 & 0xFF) }
        let frame = makeTestFrame(payload: PublishedTestBytes.revision22Payload(blob: blob))
        guard let packet = frame.dataPacket else { return XCTFail("no dataPacket") }
        guard case .published(let record) = packet else {
            return XCTFail("expected .published, got \(packet)")
        }
        XCTAssertEqual(record.marker, .revision22)
        XCTAssertNil(record.statusBlock)
        XCTAssertNil(record.filteredEcgSamples)
        XCTAssertEqual(record.lightSetting, 0x7D7C, "blob bytes 124 and 125, frame offset 0x91")
        XCTAssertEqual(record.blob.count, 163)
        XCTAssertEqual(record.blob, blob)
    }

    func testFacadeHeadIsReachableWithoutSwitching() throws {
        let packet = try XCTUnwrap(makeTestFrame(payload: PublishedTestBytes.revision22Payload()).dataPacket)
        XCTAssertEqual(packet.recordIndex, 0x011A_0701)
        XCTAssertEqual(packet.unixTime, 1_797_262_801)
        XCTAssertNil(packet.heartRate)
        XCTAssertEqual(packet.date, Date(timeIntervalSince1970: 1_797_262_801))
    }

    func testTypeByteVariantIsKeptVerbatim() throws {
        // Type byte 0x2B is accepted too; the parse must keep it verbatim.
        let frame = makeTestFrame(payload: PublishedTestBytes.filteredEcgPayload(frameType: 0x2B))
        let record = try XCTUnwrap(PublishedRecord(frame: frame))
        XCTAssertEqual(record.frameType, 0x2B)
        XCTAssertEqual(record.marker, .filteredEcg)
    }

    func testShortFilteredEcgFrameIsNil() {
        var p = PublishedTestBytes.filteredEcgPayload()
        p.removeSubrange(100...)                           // no longer a full 240-byte frame
        XCTAssertNil(PublishedRecord(frame: makeTestFrame(payload: p)))
    }

    func testShortRevision22FrameIsNil() {
        var p = PublishedTestBytes.revision22Payload()
        p.removeSubrange(100...)                           // no longer a full 188-byte frame
        XCTAssertNil(PublishedRecord(frame: makeTestFrame(payload: p)))
    }

    /// Byte 9 is a sequence number on other frame types, so a long event
    /// frame can hold 0x11 there by chance. It is not a record.
    func testOtherFrameTypesAreNil() {
        var p = PublishedTestBytes.filteredEcgPayload()
        p[0] = 0x30
        XCTAssertNil(PublishedRecord(frame: makeTestFrame(payload: p)))
    }

    func testOtherMarkersAreNil() {
        var p = PublishedTestBytes.filteredEcgPayload()
        p[1] = 0x12                                        // the historical marker
        XCTAssertNil(PublishedRecord(frame: makeTestFrame(payload: p)))
        p[1] = 0xFF
        XCTAssertNil(PublishedRecord(frame: makeTestFrame(payload: p)))
    }

    func testHeadShortOfWordCIsNil() {
        var p = PublishedTestBytes.filteredEcgPayload()
        p.removeSubrange(16...)                            // through head word A only
        XCTAssertNil(PublishedRecord(frame: makeTestFrame(payload: p)))
    }
}