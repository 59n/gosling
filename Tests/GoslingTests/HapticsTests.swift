import XCTest
@testable import Gosling

/// The 5/MG motor: golden bytes pinned against a captured working buzz and
/// the hardware measurement that fixed the loop convention (writing 3 produced FOUR buzzes).
final class HapticsTests: XCTestCase {
    func testNotificationBuzzSingleLoop() {
        XCTAssertEqual(HapticEncoder.notificationBuzz(loops: 1),
                       [0x01, 47, 152, 0, 0, 0, 0, 0, 0, 0x00, 0x00, 0x00],
                       "one buzz: overallLoop = 0, the exact captured body")
    }

    func testLoopCountWritesLoopsMinusOne() {
        XCTAssertEqual(HapticEncoder.notificationBuzz(loops: 2).last, 1)
        XCTAssertEqual(HapticEncoder.notificationBuzz(loops: 3).last, 2,
                       "measured: writing 3 produced four buzzes")
        XCTAssertEqual(HapticEncoder.notificationBuzz(loops: 5).last, 4,
                       "BuzzPattern.Long")
    }

    func testLoopCountClamps() {
        XCTAssertEqual(HapticEncoder.notificationBuzz(loops: 999).last, 7,
                       "7 is the largest value any captured body evidences")
        XCTAssertEqual(HapticEncoder.notificationBuzz(loops: 0).last, 0,
                       "loops: 0 never underflows")
    }

    func testBuzzBodyIsAlwaysTwelveBytes() {
        for loops in [0, 1, 3, 8, 999] {
            XCTAssertEqual(HapticEncoder.notificationBuzz(loops: loops).count, 12)
        }
    }

    func testOpcodes() {
        XCTAssertEqual(HapticOpcode.runBuzz, 0x13, "5/MG rejects the 4.0 opcode 79 with result 0x03")
        XCTAssertEqual(HapticOpcode.stopBuzz, 122)
    }
}