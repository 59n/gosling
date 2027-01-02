import CoreBluetooth
import XCTest
@testable import Gosling

/// The pure decisions while a hello waits for its answer.
final class HelloHandshakeTests: XCTestCase {
    private func ranOut(_ handshake: inout HelloHandshake, waited: TimeInterval = 10,
                        historyRunning: Bool = false) -> HelloHandshake.Step {
        handshake.waitRanOut(waited: waited, timeout: 10, historyRunning: historyRunning)
    }

    func testASilentStrapIsAskedThreeTimesThenReportedOnce() {
        var handshake = HelloHandshake()
        handshake.helloSent()
        XCTAssertEqual(ranOut(&handshake), .askAgain)
        handshake.helloSent()
        XCTAssertEqual(ranOut(&handshake), .askAgain)
        handshake.helloSent()
        XCTAssertEqual(ranOut(&handshake), .giveUp(reportSilence: true))
        XCTAssertEqual(ranOut(&handshake), .finished)
    }

    func testAnAnsweredHelloIsNeverSentAgain() {
        var handshake = HelloHandshake()
        handshake.helloSent()
        XCTAssertTrue(handshake.answerArrived())
        XCTAssertEqual(ranOut(&handshake), .finished)
    }

    /// A slow strap answers each of our hellos. The app hears one of them.
    func testLateAnswersToOurOwnRetriesAreNotReportedTwice() {
        var handshake = HelloHandshake()
        handshake.helloSent()
        handshake.helloSent()
        XCTAssertTrue(handshake.answerArrived())
        XCTAssertFalse(handshake.answerArrived())
        XCTAssertTrue(handshake.answerArrived(), "one we did not ask for is reported, as before")
    }

    func testAHelloThatNeverWentOutBringsNoExtraAnswer() {
        var handshake = HelloHandshake()
        handshake.helloSent()
        handshake.helloSent()
        handshake.helloWithdrawn()
        XCTAssertTrue(handshake.answerArrived())
        XCTAssertTrue(handshake.answerArrived(), "so this is one somebody else asked for")
    }

    func testARefusedHelloFallsBackToRevision1Once() {
        var handshake = HelloHandshake()
        XCTAssertFalse(handshake.helloRefused(), "no hello of ours went out on this link")
        XCTAssertEqual(handshake.revision, 3)
        handshake.helloSent()
        XCTAssertTrue(handshake.helloRefused())
        XCTAssertEqual(handshake.revision, 1)
        handshake.helloSent()
        XCTAssertFalse(handshake.helloRefused(), "refused too: the timer asks, not a loop")
        XCTAssertEqual(ranOut(&handshake), .askAgain)
    }

    /// Two revision-3 hellos went out before the first refusal came.
    func testRefusalsBringNoExtraAnswer() {
        var handshake = HelloHandshake()
        handshake.helloSent()
        handshake.helloSent()
        XCTAssertTrue(handshake.helloRefused())
        handshake.helloSent()
        XCTAssertTrue(handshake.answerArrived())
        XCTAssertFalse(handshake.helloRefused(), "the late one")
        XCTAssertTrue(handshake.answerArrived(), "so this is one somebody else asked for")
    }

    func testARefusalForPairingSubscribesAgainAndEndsWithoutASecondReport() {
        var handshake = HelloHandshake()
        handshake.helloSent()
        XCTAssertTrue(handshake.subscriptionRefused(.pairingNeeded))
        XCTAssertFalse(handshake.subscriptionRefused(.pairingNeeded), "five channels, one report")
        XCTAssertEqual(ranOut(&handshake), .resubscribeAndAsk)
        XCTAssertEqual(ranOut(&handshake), .resubscribeAndAsk)
        XCTAssertEqual(ranOut(&handshake), .giveUp(reportSilence: false))
    }

    func testAnAcceptedSubscriptionEndsThePairingState() {
        var handshake = HelloHandshake()
        handshake.helloSent()
        _ = handshake.subscriptionRefused(.pairingNeeded)
        handshake.subscriptionAccepted()
        XCTAssertEqual(ranOut(&handshake), .resubscribeAndAsk, "another channel may still be refused")
    }

    func testNoHelloGoesOutDuringAHistorySync() {
        var handshake = HelloHandshake()
        handshake.helloSent()
        for _ in 0..<5 { XCTAssertEqual(ranOut(&handshake, historyRunning: true), .waitAgain) }
        XCTAssertEqual(ranOut(&handshake), .askAgain, "none of those waits counted")
    }

    /// The app slept through the timer: the answer may be waiting behind it.
    func testAWaitThatRanFarTooLongDoesNotCount() {
        var handshake = HelloHandshake()
        handshake.helloSent()
        for _ in 0..<5 { XCTAssertEqual(ranOut(&handshake, waited: 3600), .waitAgain) }
        XCTAssertEqual(ranOut(&handshake), .askAgain)
    }

    func testDiscoveryThatNeverAnswersIsReportedToo() {
        var handshake = HelloHandshake()
        XCTAssertEqual(ranOut(&handshake), .waitAgain)
        XCTAssertEqual(ranOut(&handshake), .waitAgain)
        XCTAssertEqual(ranOut(&handshake), .giveUp(reportSilence: true))
    }

    /// The error an unpaired MG gave a Mac on 2026-12-29 is
    /// `CBATTError.insufficientEncryption`.
    func testRefusalsAreTakenFromTheBluetoothErrorCodes() {
        XCTAssertEqual(SubscriptionRefusal(CBATTError(.insufficientEncryption)), .pairingNeeded)
        XCTAssertEqual(SubscriptionRefusal(CBATTError(.insufficientAuthentication)), .pairingNeeded)
        XCTAssertEqual(SubscriptionRefusal(CBATTError(.requestNotSupported)), .refused)
        XCTAssertEqual(SubscriptionRefusal(CBError(.notConnected)), .notFromStrap)
    }
}
