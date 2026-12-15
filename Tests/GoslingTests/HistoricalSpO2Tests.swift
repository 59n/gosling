import XCTest
@testable import Gosling

/// The blood-oxygen byte (frame offset 82) and its decoded view.
/// Attested by the Dec 15 overnight wear: the byte fills only inside
/// the sleep window, as 30-record bursts at a 20-minute cadence, and
/// the burst tail carries the plausible reading.
final class HistoricalSpO2Tests: XCTestCase {
    private func record(_ payload: [UInt8]) throws -> HistoricalRecord {
        let frame = makeTestFrame(payload: payload)
        guard case .historical(let record)? = frame.dataPacket else {
            throw XCTSkip("not a historical record")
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

    /// A convergence-head value (e.g. 132, an oscillation the estimator
    /// passes through before settling): sleepSpO2 ships the raw byte,
    /// the tail-reading rule belongs to the integrator, documented on
    /// the property.
    func testConvergenceHeadShipsRaw() throws {
        let record = try record(HistoricalTestBytes.payload(spo2: 132))
        XCTAssertEqual(record.sleepSpO2, 132)
    }
}