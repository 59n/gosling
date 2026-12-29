import XCTest
@testable import Gosling

/// The 5/MG firmware alarm: golden bytes pinned against the captured REVISION_4 arm frame
/// and the rev2 run/disarm forms.
final class AlarmTests: XCTestCase {
    func testArmPayloadRev4Layout() {
        // 1970-01-02 00:00:00.123 UTC: epoch 86400 s, subseconds (123 ms)*32768/1000 = 4030.
        let p = AlarmEncoder.armPayload(wakeEpochMs: 86_400_123)
        XCTAssertEqual(p.count, 20, "the rev4 arm body is 20 bytes")
        XCTAssertEqual(p[0], 0x04, "REVISION_4")
        XCTAssertEqual(p[1], 1, "default alarmId")
        let seconds = UInt32(p[2]) | UInt32(p[3]) << 8 | UInt32(p[4]) << 16 | UInt32(p[5]) << 24
        XCTAssertEqual(seconds, 86_400, "epoch seconds, u32 LE")
        let subseconds = UInt16(p[6]) | UInt16(p[7]) << 8
        XCTAssertEqual(subseconds, 4030, "subseconds in 1/32768-s fixed point")
        XCTAssertEqual(Array(p[8...15]), HapticEncoder.waveformEffects,
                       "the haptic pattern is the canonical 47/152 effect pair")
        XCTAssertEqual(Array(p[16...17]), [0x00, 0x00], "loop control is always 0")
        XCTAssertEqual(p[18], 0x07, "overallLoop 7: the long wake train")
        XCTAssertEqual(p[19], 30, "duration 30 seconds")
    }

    func testArmPayloadClampsAbsurdDates() {
        let pre1970 = AlarmEncoder.armPayload(wakeEpochMs: -5_000_000)
        XCTAssertEqual(pre1970.count, 20)
        XCTAssertEqual(pre1970[6...7], [0x00, 0x00], "negative ms never traps the subseconds math")
        let post2106 = AlarmEncoder.armPayload(wakeEpochMs: 10_000_000_000_000)
        XCTAssertEqual(post2106.count, 20)
    }

    /// `Int64(_:)` crashes on these, so the date is clamped first.
    func testDatesNoIntegerCanHoldAreClamped() {
        func seconds(_ interval: TimeInterval) -> [UInt8] {
            let ms = AlarmEncoder.epochMs(Date(timeIntervalSince1970: interval))
            return Array(AlarmEncoder.armPayload(wakeEpochMs: ms)[2..<6])
        }
        for huge in [Double.infinity, 1e300, Date.distantFuture.timeIntervalSince1970] {
            XCTAssertEqual(seconds(huge), [0xFF, 0xFF, 0xFF, 0xFF], "\(huge) saturates at 2106")
        }
        for low in [-Double.infinity, -1e300, -5, .nan] {
            XCTAssertEqual(seconds(low), [0, 0, 0, 0], "\(low) becomes 1970")
        }
        XCTAssertEqual(AlarmEncoder.epochMs(Date(timeIntervalSince1970: 86_400.123)), 86_400_123)
    }

    func testAlarmIdIsCarried() {
        let p = AlarmEncoder.armPayload(wakeEpochMs: 0, alarmId: 3)
        XCTAssertEqual(p[1], 3)
    }

    func testRunAndDisarmRev2Forms() {
        XCTAssertEqual(AlarmEncoder.runPayload(), [0x02, 0x01])
        XCTAssertEqual(AlarmEncoder.runPayload(alarmId: 4), [0x02, 0x04])
        XCTAssertEqual(AlarmEncoder.disarmPayload(), [0x02, 0xFF])
    }

    func testOpcodes() {
        XCTAssertEqual(AlarmOpcode.arm, 66)
        XCTAssertEqual(AlarmOpcode.read, 67)
        XCTAssertEqual(AlarmOpcode.run, 68)
        XCTAssertEqual(AlarmOpcode.disarm, 69)
    }

    // MARK: AlarmBuzz

    func testStandardBuzzIsTheCapturedFrame() {
        XCTAssertEqual(AlarmEncoder.armPayload(wakeEpochMs: 86_400_123),
                       AlarmEncoder.armPayload(wakeEpochMs: 86_400_123, buzz: .standard))
        XCTAssertEqual(AlarmEncoder.armPayload(wakeEpochMs: 0).count, 20)
    }

    func testCustomBuzzFillsTheHapticBytes() throws {
        let buzz = try XCTUnwrap(AlarmBuzz(effects: [123, 122, 121, 120, 119, 228, 0, 0],
                                           repeats: 7, durationSeconds: 90, crescendo: true))
        let p = AlarmEncoder.armPayload(wakeEpochMs: 0, buzz: buzz)
        XCTAssertEqual(p.count, 21)
        XCTAssertEqual(Array(p[8..<16]), [123, 122, 121, 120, 119, 228, 0, 0])
        XCTAssertEqual(Array(p[16...]), [0x00, 0x00, 7, 90, 0x01])
    }

    func testNoCrescendoKeepsTwentyBytes() throws {
        let buzz = try XCTUnwrap(AlarmBuzz(effects: [47, 152, 0, 0, 0, 0, 0, 0], repeats: 3, durationSeconds: 30))
        let p = AlarmEncoder.armPayload(wakeEpochMs: 0, buzz: buzz)
        XCTAssertEqual(p.count, 20)
        XCTAssertEqual(p[18], 3)
    }

    func testBuzzRefusesWhatTheFirmwareRefuses() {
        XCTAssertNil(AlarmBuzz(effects: [47, 152, 0, 0, 0, 0, 0]))              // 7 effects
        XCTAssertNil(AlarmBuzz(effects: [252, 0, 0, 0, 0, 0, 0, 0]))            // effect above 251
        XCTAssertNil(AlarmBuzz(effects: [47, 0, 0, 0, 0, 0, 0, 0], repeats: 8))
        XCTAssertNil(AlarmBuzz(effects: [47, 0, 0, 0, 0, 0, 0, 0], repeats: 7, durationSeconds: 29))
        XCTAssertNil(AlarmBuzz(effects: [47, 0, 0, 0, 0, 0, 0, 0], repeats: 7, durationSeconds: 121))
        XCTAssertNotNil(AlarmBuzz(effects: [47, 0, 0, 0, 0, 0, 0, 0], repeats: 3, durationSeconds: 10))
        XCTAssertNotNil(AlarmBuzz(effects: [47, 0, 0, 0, 0, 0, 0, 0], repeats: 7, durationSeconds: 120))
    }
}
