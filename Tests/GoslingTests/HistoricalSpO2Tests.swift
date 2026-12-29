import XCTest
@testable import Gosling

/// The blood-oxygen byte (frame offset 82) and its decoded view.
/// Attested by the Dec 15 overnight wear: the byte fills only inside
/// the sleep window, as 30-record bursts at a 20-minute cadence. Bytes
/// outside 70...100 are status codes (issue #6), so only percentages
/// decode.
final class HistoricalSpO2Tests: XCTestCase {
    private func record(_ payload: [UInt8]) throws -> HistoricalRecord {
        let frame = makeTestFrame(payload: payload)
        guard case .historical(let record)? = frame.dataPacket else {
            throw WrongShape(expected: "historical record")
        }
        return record
    }

    /// The Dec 14 default: the estimator idle, byte 0, decoded nil.
    func testZeroSpO2ByteDecodesNil() throws {
        let record = try record(HistoricalTestBytes.payload(spo2: 0))
        XCTAssertEqual(record.spo2Candidate, 0)
        XCTAssertNil(record.sleepSpO2, "0 = no measurement this second")
    }

    /// A settled tail value (the burst's stable end, e.g. 99).
    func testSettledSpO2ByteDecodes() throws {
        let record = try record(HistoricalTestBytes.payload(spo2: 99))
        XCTAssertEqual(record.spo2Candidate, 99)
        XCTAssertEqual(record.sleepSpO2, 99)
    }

    /// Status codes seen inside bursts (on our strap and a second one):
    /// not percentages, so nil, with the raw byte kept.
    func testStatusCodesDecodeNil() throws {
        for code: UInt8 in [2, 4, 8, 16, 20, 32, 128, 132, 136, 144, 160, 168] {
            let record = try record(HistoricalTestBytes.payload(spo2: code))
            XCTAssertNil(record.sleepSpO2, "status code \(code)")
            XCTAssertEqual(record.spo2Candidate, code)
        }
    }

    /// The edges of the percentage range.
    func testPercentageRangeEdges() throws {
        XCTAssertEqual(try record(HistoricalTestBytes.payload(spo2: 70)).sleepSpO2, 70)
        XCTAssertEqual(try record(HistoricalTestBytes.payload(spo2: 100)).sleepSpO2, 100)
        XCTAssertNil(try record(HistoricalTestBytes.payload(spo2: 69)).sleepSpO2)
        XCTAssertNil(try record(HistoricalTestBytes.payload(spo2: 101)).sleepSpO2)
    }

    /// The step counter at frame offsets 57-58, u16 LE.
    func testStepCounterDecodes() throws {
        let record = try record(HistoricalTestBytes.payload(stepCounter: 0x0CD4))
        XCTAssertEqual(record.stepCounter, 3284)
    }
}