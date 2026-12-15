import XCTest
@testable import Gosling

/// The arm-sequence bisection knob: ``Strap/armWrites(members:)`` is pure, so
/// the experiment "which of the arm writes does the flood actually
/// need" is testable without a connected strap.
final class ArmWritesTests: XCTestCase {

    func testNilMembersSendsTheFullCanonicalSequence() {
        let writes = Strap.armWrites(members: nil)
        XCTAssertEqual(writes.count, 5)
        XCTAssertEqual(writes.map(\.command), [81, 106, 139, 20, 124])
        // Order is load-bearing: 81 first, ECG generation START last.
        XCTAssertEqual(writes.first?.params, [0x01])
        XCTAssertEqual(writes.last?.params, [0x01, 0x02])
    }

    func testMembersNarrowsTheSequenceInCanonicalOrder() {
        // An unsorted member list must still come out in canonical order.
        let writes = Strap.armWrites(members: [124, 81, 139])
        XCTAssertEqual(writes.map(\.command), [81, 139, 124])
    }

    func testUnknownMemberIsIgnored() {
        let writes = Strap.armWrites(members: [81, 250])
        XCTAssertEqual(writes.map(\.command), [81])
    }

    func testEmptyMemberListSendsNothing() {
        XCTAssertTrue(Strap.armWrites(members: []).isEmpty)
    }

    func testEveryArmMemberKeepsItsAttestedPayload() {
        // The payloads are hardware-verified forms; a typo in the table would
        // silently change the experiment.
        let writes = Strap.armWrites(members: nil)
        let expected: [UInt8: [UInt8]] = [
            81: [0x01], 106: [0x01, 0x01], 139: [0x01, 0x01],
            20: [0x00], 124: [0x01, 0x02],
        ]
        for write in writes {
            XCTAssertEqual(write.params, expected[write.command],
                           "command \(write.command) payload changed")
        }
    }

    func testArmSequenceLeavesNoLastingSetting() {
        // The wrist selection (123) and raw-save toggle (125) outlive the
        // stream, so the arm sequence must never send them, even via the knob.
        let commands = Strap.armWrites(members: nil).map(\.command)
        XCTAssertFalse(commands.contains(123), "wrist selection is persistent")
        XCTAssertFalse(commands.contains(125), "raw-save toggle outlives the stream")
        XCTAssertTrue(Strap.armWrites(members: [123, 125]).isEmpty)
    }
}
