import CoreBluetooth
import XCTest
@testable import Gosling

/// The connection logic of ``Strap`` against a stand-in for CoreBluetooth.
@MainActor
final class StrapLinkTests: XCTestCase {
    /// Counts the calls and keeps the writes. A connect never completes by
    /// itself: the test says when the link comes up. Like the real one, it has
    /// a target only from finding it until it is closed.
    private final class FakeRadio: StrapRadio {
        weak var strap: Strap?
        var isOpen = false, canWrite = false, radioHasTarget = false
        /// False: iOS does not know the strap, so finding it is a scan.
        var knowsStrap = true
        /// False: the system still holds a connection to the strap.
        var radioLinkIsGone = true
        var opens = 0, finds = 0, connects = 0, cancels = 0, discovers = 0, resubscribes = 0
        var writes: [(payload: [UInt8], withResponse: Bool)] = []

        func radioOpen() { isOpen = true; opens += 1 }
        func radioClose() { isOpen = false; canWrite = false; radioHasTarget = false }
        func radioFind() {
            finds += 1
            guard knowsStrap else { return }
            radioHasTarget = true
            strap?.issueConnect()
        }
        func radioConnect() { connects += 1 }
        func radioCancel() { cancels += 1 }
        func radioDiscover() { discovers += 1 }
        func radioResubscribe() { resubscribes += 1 }
        var radioCanWrite: Bool { canWrite }
        func radioWrite(_ payload: Data, withResponse: Bool) { writes.append((Array(payload), withResponse)) }

        var hellos: Int { writes.filter { $0.payload == Strap.clientHello }.count }
        /// The command numbers written, in order.
        var commands: [UInt8] { writes.map { $0.payload[10] } }
    }

    private let strapA = "00000000-0000-0000-0000-00000000000A"
    private let strapB = "00000000-0000-0000-0000-00000000000B"

    /// A strap that was told to connect, with Bluetooth on.
    private func connecting() -> (Strap, FakeRadio) {
        let strap = Strap(), radio = FakeRadio()
        radio.strap = strap
        strap.testRadio = radio
        strap.connect(to: strapA)
        strap.bluetoothChanged(to: .poweredOn)
        return (strap, radio)
    }

    /// The same, with the link up and the hello sent.
    private func linked() -> (Strap, FakeRadio) {
        let (strap, radio) = connecting()
        linkUp(strap, radio)
        return (strap, radio)
    }

    private func linkUp(_ strap: Strap, _ radio: FakeRadio) {
        strap.linkCameUp(restored: false)
        radio.canWrite = true
        strap.sendHelloIfReady()
    }

    private func drop(_ strap: Strap, _ radio: FakeRadio, after seconds: Int) {
        strap.linkUpAt = .now - .seconds(seconds)
        radio.canWrite = false
        strap.linkDropped(nil)
    }

    /// The SUCCESS hello reply of the bundled capture.
    private func helloReply() throws -> [UInt8] {
        try Fixture.bundled("hello-session-20261213").events[2].rawBytes
    }

    // MARK: Pairing and other refusals

    func testARefusedSubscriptionAsksForPairingOnceAndTriesAgain() {
        let (strap, radio) = linked()
        var problems: [Strap.LinkProblem] = []
        strap.onLinkProblem = { problems.append($0) }
        for channel in Channel.strapNotifies {
            strap.subscriptionAnswered(channel, isNotifying: false, error: CBATTError(.insufficientEncryption))
        }
        XCTAssertEqual(problems, [.pairingNeeded])
        XCTAssertEqual(strap.phase, .connected, "the standard services still work: the link stays")
        strap.commandWriteAnswered(nil)

        for _ in 0..<6 { strap.helloTimerFired(); strap.commandWriteAnswered(nil) }
        XCTAssertEqual(radio.resubscribes, 2, "with a limit")
        XCTAssertEqual(radio.hellos, 3)
        XCTAssertEqual(problems, [.pairingNeeded], "the silence has its explanation already")
        strap.disconnect()
    }

    func testAnotherRefusalNamesTheChannelAndStandardServicesStayQuiet() {
        let (strap, _) = linked()
        var problems: [Strap.LinkProblem] = []
        strap.onLinkProblem = { problems.append($0) }
        strap.subscriptionAnswered(Channel.heartRateMeasurement, isNotifying: false,
                                   error: CBATTError(.insufficientEncryption))
        strap.subscriptionAnswered(Channel.events, isNotifying: false, error: CBError(.notConnected))
        XCTAssertEqual(problems, [])
        strap.subscriptionAnswered(Channel.events, isNotifying: false, error: CBATTError(.requestNotSupported))
        guard case .subscriptionRefused(let text)? = problems.first, problems.count == 1 else {
            return XCTFail("\(problems)")
        }
        XCTAssertTrue(text.hasPrefix("fd4b-events"), text)
        strap.disconnect()
    }

    // MARK: A strap that says nothing

    func testASilentStrapIsReportedAndTheLinkStays() async throws {
        let (strap, radio) = connecting()
        strap.helloAnswerTimeout = 0.1
        var problems: [Strap.LinkProblem] = []
        strap.onLinkProblem = { problems.append($0) }
        linkUp(strap, radio)
        // The strap takes each write and answers nothing.
        for _ in 0..<12 {
            try await Task.sleep(for: .seconds(0.05))
            strap.commandWriteAnswered(nil)
        }
        try await Task.sleep(for: .seconds(0.3))
        XCTAssertEqual(problems, [.strapError(.silentStrap)])
        XCTAssertEqual(radio.hellos, 3)
        XCTAssertEqual(strap.phase, .connected)
        XCTAssertEqual(radio.cancels, 0)
        strap.disconnect()
    }

    // MARK: A strap that refuses the revision-3 hello (issue #9)

    /// The bundled reply, made into the shorter revision-1 form: a made-up
    /// frame, no capture of firmware 50.41. The result is at offset 12 and the
    /// body starts at 13.
    private func olderHelloReply(result: UInt8) throws -> [UInt8] {
        var payload = Array(try helloReply()[8..<120])
        payload[4] = result
        payload[5] = 1
        return makeTestFrame(payload: payload).raw
    }

    /// The bytes the reporter of issue #9 sent to a 5.0 on 50.41.1.0, which
    /// answered them.
    func testTheRevision1HelloIsTheOneThatWorkedOnAStrap() {
        XCTAssertEqual(Strap.clientHelloRevision1, Frame.build(command: 0x91, params: [1]))
        XCTAssertEqual(Strap.clientHello, Frame.build(command: 0x91, params: [3]))
        XCTAssertEqual(Array(Strap.clientHelloRevision1.suffix(4)), [0x01, 0x54, 0x9E, 0x8C])
    }

    func testARefusedHelloIsAskedAgainInTheOlderForm() throws {
        let (strap, radio) = linked()
        var hellos: [Hello] = [], problems: [Strap.LinkProblem] = []
        strap.onHello = { hellos.append($0) }
        strap.onLinkProblem = { problems.append($0) }
        // The refusal can come before the answer to the write.
        strap.ingestFrameBytes(try olderHelloReply(result: 0))
        XCTAssertEqual(radio.writes.count, 1)
        strap.commandWriteAnswered(nil)
        XCTAssertEqual(radio.writes.map(\.payload), [Strap.clientHello, Strap.clientHelloRevision1])
        XCTAssertEqual(hellos, [])

        strap.ingestFrameBytes(try olderHelloReply(result: 2))
        XCTAssertEqual(hellos, [], "pending is no answer and no refusal")
        strap.ingestFrameBytes(try olderHelloReply(result: 1))
        XCTAssertEqual(hellos.count, 1)
        XCTAssertEqual(hellos.first?.firmware, "50.44.1.0", "the fields sit where they do in revision 3")
        XCTAssertNil(hellos.first?.lock)
        for _ in 0..<4 { strap.commandWriteAnswered(nil); strap.helloTimerFired() }
        XCTAssertEqual(radio.commands, [0x91, 0x91, 0x0A, 0x0B], "the clock, and no more hellos")
        XCTAssertEqual(problems, [])
        strap.disconnect()
    }

    func testAStrapThatRefusesBothFormsIsReportedWithoutALoop() throws {
        let (strap, radio) = linked()
        var problems: [Strap.LinkProblem] = []
        strap.onLinkProblem = { problems.append($0) }
        for _ in 0..<5 {
            strap.commandWriteAnswered(nil)
            strap.ingestFrameBytes(try olderHelloReply(result: 0))
        }
        XCTAssertEqual(radio.writes.count, 2)
        for _ in 0..<4 { strap.commandWriteAnswered(nil); strap.helloTimerFired() }
        XCTAssertEqual(problems, [.strapError(.silentStrap)])
        XCTAssertEqual(radio.hellos, 1, "revision 3 is not asked for again")
        XCTAssertEqual(radio.writes.count, 4)
        strap.disconnect()
    }

    /// A hello in the middle of a sync stops its data.
    func testTheOlderHelloWaitsForARunningSync() throws {
        let (strap, radio) = linked()
        let session = strap.syncHistory()
        strap.ingestFrameBytes(try olderHelloReply(result: 0))
        for _ in 0..<4 { strap.commandWriteAnswered(nil) }
        strap.helloTimerFired()
        XCTAssertEqual(radio.commands.filter { $0 == 0x91 }.count, 1)
        session.abort()
        for _ in 0..<4 { strap.commandWriteAnswered(nil) }
        strap.helloTimerFired()
        XCTAssertEqual(radio.writes.last?.payload, Strap.clientHelloRevision1)
        strap.disconnect()
    }

    func testTheNextLinkStartsWithRevision3Again() throws {
        let (strap, radio) = linked()
        strap.ingestFrameBytes(try olderHelloReply(result: 0))
        strap.clearLinkReceiveState()
        strap.sendHelloIfReady()
        XCTAssertEqual(radio.writes.last?.payload, Strap.clientHello)
        strap.disconnect()
    }

    func testAHelloStillOnItsWayIsNotQueuedTwice() {
        let (strap, radio) = linked()
        strap.helloTimerFired()
        XCTAssertEqual(radio.hellos, 1, "its write was not even answered yet")
        strap.commandWriteAnswered(nil)
        strap.helloTimerFired()
        XCTAssertEqual(radio.hellos, 2)
        strap.disconnect()
    }

    func testAnUnusableServiceIsReportedAndEndsTheWait() {
        let (strap, radio) = linked()
        var problems: [Strap.LinkProblem] = []
        strap.onLinkProblem = { problems.append($0) }
        strap.strapServiceUnusable("missing")
        strap.commandWriteAnswered(nil)
        for _ in 0..<4 { strap.helloTimerFired() }
        XCTAssertEqual(problems, [.serviceUnavailable("missing")])
        XCTAssertEqual(radio.hellos, 1)
        strap.disconnect()
    }

    // MARK: The clock and the order of commands

    /// SET_CLOCK in the middle of a history sync stops its data, so a sync
    /// started in onHello has to come after both clock commands.
    func testTheClockGoesOutBeforeASyncStartedInOnHello() throws {
        let (strap, radio) = linked()
        strap.commandWriteAnswered(nil)
        var hellos = 0
        strap.onHello = { _ in hellos += 1; strap.syncHistory() }
        strap.ingestFrameBytes(try helloReply())
        for _ in 0..<5 { strap.commandWriteAnswered(nil) }
        XCTAssertEqual(radio.commands, [0x91, 0x0A, 0x0B, 0x14, 0x22, 0x16])
        strap.helloTimerFired()
        XCTAssertEqual(radio.hellos, 1, "answered: never asked again")
        XCTAssertEqual(hellos, 1)
        strap.disconnect()
    }

    func testARefusedWriteIsRetriedBeforeTheNextCommandGoesOut() {
        let (strap, radio) = linked()
        strap.commandWriteAnswered(nil)
        radio.writes = []
        strap.syncHistory()
        XCTAssertEqual(radio.commands, [0x14])
        var refusals = 0
        strap.onWriteRefusal = { _ in refusals += 1 }
        strap.commandWriteAnswered(CBATTError(.writeNotPermitted))
        XCTAssertEqual(radio.commands, [0x14, 0x14, 0x22])
        XCTAssertEqual(radio.writes.map(\.withResponse), [true, false, true])
        strap.commandWriteAnswered(nil)
        strap.commandWriteAnswered(nil)
        XCTAssertEqual(radio.commands, [0x14, 0x14, 0x22, 0x16], "accepted writes are never sent again")
        XCTAssertEqual(refusals, 1)
        strap.disconnect()
    }

    /// didConnect starts clean, whatever the last link left behind.
    func testANewLinkStartsClean() {
        let (strap, radio) = connecting()
        strap.helloSent = true
        strap.clockedThisLink = true
        strap.fragmentBuffers[Channel.events] = FrameAccumulator()
        _ = strap.commandWrites.add(Data([1]))
        linkUp(strap, radio)
        XCTAssertEqual(radio.hellos, 1)
        XCTAssertFalse(strap.clockedThisLink)
        XCTAssertTrue(strap.fragmentBuffers.isEmpty)
        strap.disconnect()
    }

    /// A sync started before the hello was answered. Asking again would stop
    /// its data, so the silence is not held against the strap, and the clock
    /// waits for the end of the sync.
    func testASyncBeforeTheHelloAnswerIsLeftInPeace() throws {
        let (strap, radio) = linked()
        var problems: [Strap.LinkProblem] = []
        strap.onLinkProblem = { problems.append($0) }
        let session = strap.syncHistory()
        for _ in 0..<4 { strap.commandWriteAnswered(nil) }
        for _ in 0..<5 { strap.helloTimerFired() }
        XCTAssertEqual(problems, [])
        XCTAssertEqual(radio.hellos, 1)

        var hellos = 0
        strap.onHello = { _ in hellos += 1 }
        strap.ingestFrameBytes(try helloReply())
        XCTAssertEqual(hellos, 1)
        XCTAssertEqual(radio.commands, [0x91, 0x14, 0x22, 0x16], "no clock in the middle")

        session.abort()
        for _ in 0..<3 { strap.commandWriteAnswered(nil) }
        XCTAssertEqual(radio.commands, [0x91, 0x14, 0x22, 0x16, 0x14, 0x0A, 0x0B])
        strap.disconnect()
    }

    func testTheHeldClockGoesOutBeforeTheNextSyncAndNotToADeadLink() throws {
        let (strap, radio) = linked()
        strap.syncHistory()
        strap.ingestFrameBytes(try helloReply())
        strap.syncHistory()
        for _ in 0..<10 { strap.commandWriteAnswered(nil) }
        XCTAssertEqual(radio.commands, [0x91, 0x14, 0x22, 0x16, 0x0A, 0x0B, 0x14, 0x22, 0x16])
        XCTAssertFalse(strap.clockHeld)

        strap.clockHeld = true
        drop(strap, radio, after: 5)
        XCTAssertFalse(strap.clockHeld)
        strap.disconnect()
    }

    /// The retry waits behind another command when the answer arrives.
    func testAWaitingHelloIsWithdrawnWhenTheAnswerArrives() throws {
        let (strap, radio) = linked()
        strap.commandWriteAnswered(nil)
        strap.autoClockOnHello = false
        strap.buzz()
        strap.helloTimerFired()
        XCTAssertTrue(strap.commandWrites.contains(Data(Strap.clientHello)))
        var hellos = 0
        strap.onHello = { _ in hellos += 1 }
        strap.ingestFrameBytes(try helloReply())
        strap.commandWriteAnswered(nil)
        XCTAssertEqual(radio.hellos, 1, "it never goes out")
        strap.ingestFrameBytes(try helloReply())
        XCTAssertEqual(hellos, 2, "and no answer to it is waited for")
        strap.disconnect()
    }

    func testARepeatedHelloGoesAheadOfWaitingCommands() {
        let (strap, radio) = linked()
        strap.commandWriteAnswered(nil)
        strap.syncHistory().abort()     // 0x14 under way, 0x22, 0x16, 0x14 waiting
        strap.helloTimerFired()
        strap.commandWriteAnswered(nil)
        XCTAssertEqual(radio.commands, [0x91, 0x14, 0x91])
        strap.disconnect()
    }

    func testTheHelloTimerRunsFromLinkUp() {
        let (strap, radio) = connecting()
        XCTAssertNil(strap.helloTimer)
        strap.linkCameUp(restored: false)
        XCTAssertNotNil(strap.helloTimer, "also covers a discovery that never answers")
        strap.disconnect()
        XCTAssertFalse(radio.isOpen)
    }

    // MARK: A write without an answer

    func testAWriteThatIsNeverAnsweredDoesNotBlockTheRest() {
        let (strap, radio) = linked()
        XCTAssertEqual(strap.writeTimer?.isValid, true)
        strap.syncHistory()
        XCTAssertEqual(radio.commands, [0x91])
        strap.writeDeadlinePassed()
        XCTAssertEqual(radio.commands, [0x91, 0x14, 0x22, 0x16])
        XCTAssertEqual(radio.writes.map(\.withResponse), [true, false, false, false])
        XCTAssertNil(strap.writeTimer, "nothing to wait for")

        // The late answer is a refusal. Nothing goes out for it.
        strap.commandWriteAnswered(CBATTError(.writeNotPermitted))
        XCTAssertEqual(radio.writes.count, 4)
        strap.buzz()
        XCTAssertEqual(radio.writes.last?.withResponse, true, "answers are asked for again")
        XCTAssertNotNil(strap.writeTimer)
        strap.disconnect()
        XCTAssertNil(strap.writeTimer)
    }

    func testEveryAnsweredWriteGivesTheNextItsOwnDeadline() {
        let (strap, radio) = linked()
        strap.buzz()
        let first = strap.writeTimer
        strap.commandWriteAnswered(nil)
        XCTAssertEqual(first?.isValid, false)
        XCTAssertEqual(strap.writeTimer?.isValid, true)
        strap.commandWriteAnswered(nil)
        XCTAssertNil(strap.writeTimer)
        strap.disconnect()
        XCTAssertFalse(radio.isOpen)
    }

    // MARK: Drops and the cooldown

    func testASettledLinkReconnectsAtOnce() {
        let (strap, radio) = linked()
        drop(strap, radio, after: 60)
        XCTAssertEqual(radio.connects, 2)
        XCTAssertEqual(strap.phase, .connecting)
        strap.disconnect()
    }

    /// iOS says the time is up before the cooldown is over: the connect goes
    /// out then, once, and the timer that fires later finds nothing to do.
    func testAnEarlyEndOfTheCooldownConnectsExactlyOnce() {
        let (strap, radio) = linked()
        drop(strap, radio, after: 5)
        XCTAssertEqual(strap.phase, .reconnecting(after: 30))
        XCTAssertEqual(radio.connects, 1)
        let generation = strap.connectionGeneration
        strap.endCooldown(generation: generation)
        XCTAssertEqual(radio.connects, 2)
        XCTAssertEqual(strap.phase, .connecting)
        strap.endCooldown(generation: generation)
        XCTAssertEqual(radio.connects, 2)

        // Nor may that old timer end the NEXT cooldown early.
        strap.connectFailed(nil)
        XCTAssertEqual(strap.phase, .reconnecting(after: 30))
        strap.endCooldown(generation: generation)
        XCTAssertEqual(radio.connects, 2)
        strap.disconnect()
    }

    func testAFailureDuringTheCooldownIsNotASecondDrop() {
        let (strap, radio) = linked()
        var drops = 0
        strap.onDisconnect = { _ in drops += 1 }
        drop(strap, radio, after: 5)
        let generation = strap.connectionGeneration
        strap.connectFailed(nil)
        XCTAssertEqual(drops, 1)
        XCTAssertEqual(strap.connectionGeneration, generation, "the same cooldown runs on")
        strap.disconnect()
    }

    func testALinkThatComesUpEndsTheCooldown() {
        let (strap, radio) = linked()
        drop(strap, radio, after: 5)
        let generation = strap.connectionGeneration
        linkUp(strap, radio)
        XCTAssertFalse(strap.reconnectScheduled)
        XCTAssertNil(strap.cooldownHold)
        strap.endCooldown(generation: generation)
        XCTAssertEqual(strap.phase, .connected)
        strap.disconnect()
    }

    func testAutoReconnectSwitchedOffDuringTheCooldown() {
        for asksAgain in [false, true] {
            let (strap, radio) = linked()
            drop(strap, radio, after: 5)
            strap.autoReconnect = false
            if asksAgain { strap.connect(to: strapA) }
            strap.endCooldown(generation: strap.connectionGeneration)
            XCTAssertEqual(strap.phase, asksAgain ? .connecting : .disconnected)
            XCTAssertEqual(radio.connects, asksAgain ? 2 : 1)
            strap.disconnect()
        }
    }

    /// The hold keeps the app awake: it must not outlive the connection.
    func testAStrapFreedDuringTheCooldownReleasesItsHold() throws {
        let radio = FakeRadio()
        var strap: Strap? = Strap()
        radio.strap = strap
        strap?.testRadio = radio
        strap?.connect(to: strapA)
        strap?.bluetoothChanged(to: .poweredOn)
        strap?.connectFailed(nil)
        let done = try XCTUnwrap(strap?.cooldownHold).done
        XCTAssertEqual(done.wait(timeout: .now()), .timedOut)
        weak let freed = strap
        strap = nil
        XCTAssertNil(freed)
        XCTAssertEqual(done.wait(timeout: .now()), .success)
    }

    func testARestoredLinkIsMarkedUntilItEnds() {
        let (strap, radio) = connecting()
        strap.linkCameUp(restored: true)
        XCTAssertTrue(strap.restoredLink, "its subscriptions can be stale")
        drop(strap, radio, after: 60)
        XCTAssertFalse(strap.restoredLink)
        strap.disconnect()
    }

    // MARK: connect(to:)

    func testConnectWorksAfterADropWithoutAutoReconnect() {
        let (strap, radio) = linked()
        strap.autoReconnect = false
        drop(strap, radio, after: 60)
        XCTAssertEqual(strap.phase, .disconnected)
        strap.connect(to: strapA)
        XCTAssertEqual(strap.phase, .connecting)
        XCTAssertEqual(radio.connects, 2)
        strap.disconnect()
    }

    func testConnectWorksAfterAFailureAlsoToAnotherStrap() {
        let (strap, radio) = connecting()
        strap.autoReconnect = false
        strap.connectFailed(nil)
        XCTAssertEqual(strap.phase, .failed("connect failed"))
        strap.connect(to: strapB)
        XCTAssertEqual(strap.wantedIdentifier, strapB)
        XCTAssertEqual(strap.phase, .connecting)
        XCTAssertEqual(radio.connects, 2)
        strap.disconnect()
    }

    func testConnectToTheSameStrapIsHarmlessMeanwhile() {
        let (strap, radio) = connecting()
        strap.connect(to: strapA)
        XCTAssertEqual(radio.connects, 1)
        linkUp(strap, radio)
        strap.connect(to: strapA)
        XCTAssertEqual(strap.phase, .connected)
        drop(strap, radio, after: 5)
        strap.connect(to: strapA)
        XCTAssertEqual(strap.phase, .reconnecting(after: 30), "the cooldown is not cut short")
        XCTAssertEqual(radio.connects, 1)
        strap.disconnect()
    }

    func testConnectToAnotherStrapLeavesTheFirst() {
        let (strap, radio) = linked()
        var phases: [Strap.ConnectionPhase] = []
        var drops = 0
        strap.onPhase = { phases.append($0) }
        strap.onDisconnect = { _ in drops += 1 }
        strap.connect(to: strapB)
        XCTAssertEqual(radio.cancels, 1)
        XCTAssertEqual(phases, [.disconnected, .connecting])
        XCTAssertEqual(drops, 0)
        strap.bluetoothChanged(to: .poweredOn)
        XCTAssertEqual(radio.connects, 2)
        strap.disconnect()
    }

    /// The app goes back to its strap on every .disconnected. The call that
    /// was changing straps wins.
    func testTheOuterConnectWinsOverOneFromItsOwnDisconnect() {
        for other in [strapA, strapB, "00000000-0000-0000-0000-00000000000C"] {
            let (strap, radio) = linked()
            strap.onPhase = { if $0 == .disconnected { strap.connect(to: other) } }
            strap.connect(to: strapB)
            XCTAssertEqual(strap.wantedIdentifier, strapB)
            XCTAssertEqual(strap.phase, .connecting)
            XCTAssertTrue(radio.isOpen)
            strap.bluetoothChanged(to: .poweredOn)
            XCTAssertEqual(radio.connects, 2)
            strap.onPhase = nil
            strap.disconnect()
        }
    }

    func testDisconnectEndsAPendingAttemptAndItsWatchdog() {
        let (strap, radio) = connecting()
        XCTAssertNotNil(strap.connectWatchdog)
        strap.disconnect()
        XCTAssertNil(strap.connectWatchdog)
        XCTAssertNil(strap.connectIssuedAt)
        XCTAssertEqual(radio.cancels, 1)
    }

    // MARK: Calls from inside the callbacks

    /// Every log line that has something to do after it, with a disconnect()
    /// inside. Nothing may happen on the connection any more.
    func testDisconnectInsideOnLog() {
        let cases: [(line: String, act: (Strap, FakeRadio) -> Void)] = [
            ("link dropped after", { strap, _ in
                strap.linkUpAt = .now - .seconds(60)
                strap.linkDropped(nil)
            }),
            ("Bluetooth went away", { strap, _ in strap.bluetoothChanged(to: .poweredOff) }),
            ("connect attempt failed", { strap, _ in
                strap.linkUpAt = nil
                strap.connectFailed(nil)
            }),
            ("connect pending", { strap, _ in
                strap.linkUpAt = nil
                strap.connectIssuedAt = .now - .seconds(601)
                strap.connectWatchdogFired()
            }),
            ("giving up", { strap, _ in for _ in 0..<3 { strap.helloTimerFired() } }),
            ("write REFUSED", { strap, _ in strap.commandWriteAnswered(CBATTError(.writeNotPermitted)) }),
            ("command 0x13", { strap, _ in strap.buzz() }),
        ]
        for (line, act) in cases {
            let (strap, radio) = linked()
            var seen = false, late: [String] = []
            strap.onLog = { text in
                guard text.contains(line), !seen else { return }
                seen = true
                strap.disconnect()
                strap.onPhase = { late.append("\($0)") }
                strap.onWriteRefusal = { _ in late.append("refusal") }
                strap.onLinkProblem = { late.append("\($0)") }
            }
            act(strap, radio)
            XCTAssertTrue(seen, line)
            XCTAssertEqual(late, [], line)
            XCTAssertEqual(strap.phase, .disconnected, line)
            XCTAssertFalse(strap.wantsLink, line)
            XCTAssertFalse(strap.reconnectScheduled, line)
            XCTAssertNil(strap.connectIssuedAt, line)
            XCTAssertEqual(radio.connects, 1, line)
            XCTAssertEqual(strap.commandWrites.add(Data([1])), Data([1]), "\(line): nothing left in the queue")
        }
    }

    /// The same with another strap: the connection to it must stand.
    func testConnectInsideOnLogStands() {
        let (strap, radio) = linked()
        strap.onLog = { [strapB] in if $0.contains("link dropped after") { strap.connect(to: strapB) } }
        drop(strap, radio, after: 60)
        XCTAssertEqual(strap.wantedIdentifier, strapB)
        XCTAssertNil(strap.connectIssuedAt, "nothing goes out for the old strap")
        strap.bluetoothChanged(to: .poweredOn)
        XCTAssertEqual(radio.connects, 2)
        strap.disconnect()
    }

    /// The watchdog's one-use flag may not end up on the app's own attempt.
    func testAStalledAttemptWithoutAutoReconnectStaysPending() {
        let (strap, radio) = connecting()
        strap.autoReconnect = false
        strap.connectIssuedAt = .now - .seconds(601)
        strap.connectWatchdogFired()
        XCTAssertEqual(strap.phase, .connecting)
        XCTAssertNotNil(strap.connectIssuedAt)
        XCTAssertEqual(radio.connects, 2)
        strap.linkDropped(nil)   // the answer to our own cancel
        XCTAssertEqual(strap.phase, .connecting)
        strap.disconnect()
    }

    /// A timer that fires long after its time was held up by a suspended app:
    /// the finished connect may be waiting behind it.
    func testAnOverdueWatchdogWaitsAMoment() {
        let (strap, radio) = connecting()
        strap.connectIssuedAt = .now - .seconds(3600)
        strap.connectWatchdogDue = .now - .seconds(3000)
        strap.connectWatchdogFired()
        XCTAssertEqual(radio.connects, 1, "not cancelled yet")
        XCTAssertNotNil(strap.connectWatchdog)
        XCTAssertLessThan(strap.connectWatchdog?.fireDate.timeIntervalSinceNow ?? 999, 6)
        strap.connectWatchdogFired()   // in time now, and still no answer
        XCTAssertEqual(radio.connects, 2)
        strap.disconnect()
    }

    func testAnInfiniteStallTimeoutNeverCancels() {
        for timeout in [TimeInterval.infinity, .greatestFiniteMagnitude] {
            let (strap, radio) = connecting()
            strap.connectStallTimeout = timeout
            strap.markConnectIssued()
            strap.connectWatchdogFired()
            XCTAssertNotNil(strap.connectIssuedAt)
            XCTAssertEqual(radio.connects, 1)
            strap.disconnect()
        }
    }

    /// autoReconnect goes off between the watchdog's cancel and its answer.
    func testAnUnwantedAttemptEndsOnceAndAFreshConnectSurvivesTheLateAnswer() {
        let (strap, radio) = linked()
        drop(strap, radio, after: 60)
        var drops = 0
        strap.onDisconnect = { _ in drops += 1 }
        strap.connectIssuedAt = .now - .seconds(601)
        strap.connectWatchdogFired()
        strap.autoReconnect = false
        strap.connectFailed(nil)   // the answer to the cancel
        XCTAssertEqual(strap.phase, .disconnected)
        XCTAssertNil(strap.connectIssuedAt)
        XCTAssertEqual(radio.cancels, 2, "nothing stays pending")
        strap.connect(to: strapA)
        strap.connectFailed(nil)   // the answer to cancelling the second attempt
        XCTAssertEqual(strap.phase, .connecting)
        XCTAssertNotNil(strap.connectIssuedAt)
        XCTAssertEqual(drops, 0)
        strap.disconnect()
    }

    func testTheFirstHelloIsRetriedWhenRefused() {
        let (strap, radio) = linked()
        strap.commandWriteAnswered(CBATTError(.writeNotPermitted))
        XCTAssertEqual(radio.hellos, 2)
        strap.disconnect()
    }

    func testARefusedCommandIsRetriedAlsoAfterTheHelloAnswer() throws {
        let (strap, radio) = linked()
        strap.commandWriteAnswered(nil)
        strap.ingestFrameBytes(try helloReply())
        for _ in 0..<4 { strap.commandWriteAnswered(nil) }
        radio.writes = []
        strap.buzz(loops: 1)
        strap.commandWriteAnswered(CBATTError(.writeNotPermitted))
        XCTAssertEqual(radio.writes.count, 2)
        strap.disconnect()
    }

    func testARefusedRepeatHelloIsNotSentOnceMoreAfterTheAnswer() throws {
        let (strap, radio) = linked()
        strap.commandWriteAnswered(nil)
        strap.helloTimerFired()
        XCTAssertEqual(radio.hellos, 2)
        strap.ingestFrameBytes(try helloReply())
        var hellos = 0
        strap.onHello = { _ in hellos += 1 }
        strap.commandWriteAnswered(CBATTError(.writeNotPermitted))
        XCTAssertEqual(radio.hellos, 2)
        strap.ingestFrameBytes(try helloReply())
        XCTAssertEqual(hellos, 1, "no extra answer is expected any more")
        strap.disconnect()
    }

    func testAFreshAttemptOnAnotherStrapReportsItsFailure() {
        let (strap, radio) = linked()
        drop(strap, radio, after: 60)
        strap.connectIssuedAt = .now - .seconds(601)
        strap.connectWatchdogFired()
        strap.autoReconnect = false
        strap.connectFailed(nil)
        var drops = 0
        strap.onDisconnect = { _ in drops += 1 }
        strap.connect(to: strapB)
        strap.connectFailed(nil)
        XCTAssertEqual(drops, 1)
        strap.disconnect()
    }

    func testConnectInsideTheWatchdogsLastPhase() {
        let (strap, radio) = linked()
        drop(strap, radio, after: 60)
        strap.autoReconnect = false
        strap.onPhase = { [strapB] in if $0 == .disconnected { strap.connect(to: strapB) } }
        strap.connectIssuedAt = .now - .seconds(601)
        strap.connectWatchdogFired()
        XCTAssertEqual(strap.phase, .connecting)
        XCTAssertFalse(strap.watchdogCancelInFlight)
        XCTAssertEqual(radio.connects, 3)
        strap.onPhase = nil
        strap.disconnect()
    }

    func testACommandFromInsideOnLogDoesNotOvertake() {
        let (strap, radio) = linked()
        strap.commandWriteAnswered(nil)
        var nested = false
        strap.onLog = { text in
            guard text.contains("command 0xA "), !nested else { return }
            nested = true
            strap.toggleLiveSteps(on: true)
        }
        strap.setClock()
        for _ in 0..<3 { strap.commandWriteAnswered(nil) }
        XCTAssertEqual(radio.commands.first { $0 != 0x91 }, 0x0A)
        XCTAssertEqual(radio.commands.count, 4)
        strap.disconnect()
    }

    func testDisconnectWhileTheClockIsSetReportsNoHello() throws {
        let (strap, radio) = linked()
        var hellos = 0
        strap.onHello = { _ in hellos += 1 }
        strap.onLog = { if $0.contains("command 0xA ") { strap.disconnect() } }
        strap.ingestFrameBytes(try helloReply())
        XCTAssertEqual(strap.phase, .disconnected)
        XCTAssertEqual(hellos, 0)
        XCTAssertFalse(radio.isOpen)
    }

    /// Two frames in one notification, and the app leaves at the first.
    func testNothingArrivesAfterADisconnectInOnFrame() throws {
        let (strap, radio) = linked()
        var frames = 0
        strap.onFrame = { _ in frames += 1; strap.disconnect() }
        let frame = Frame.build(command: 3, params: [1], seq: 1)
        strap.ingestNotification(frame + frame, on: Channel.commandFromStrap)
        XCTAssertEqual(frames, 1)
        XCTAssertFalse(radio.isOpen)
    }

    func testDisconnectInsideTheConnectingPhaseOpensNothing() {
        let strap = Strap(), radio = FakeRadio()
        radio.strap = strap
        strap.testRadio = radio
        strap.onPhase = { if $0 == .connecting { strap.disconnect() } }
        strap.connect(to: strapA)
        XCTAssertEqual(strap.phase, .disconnected)
        XCTAssertEqual(radio.opens, 0)
    }

    func testDisconnectAndConnectInsideOnDisconnect() {
        for lifetime in [5, 60] {
            let (strap, radio) = linked()
            strap.onDisconnect = { [strapB] _ in
                strap.disconnect()
                strap.connect(to: strapB)
            }
            drop(strap, radio, after: lifetime)
            XCTAssertEqual(strap.phase, .connecting)
            XCTAssertFalse(strap.reconnectScheduled)
            XCTAssertEqual(radio.connects, 1, "nothing goes out for the old strap")
            strap.bluetoothChanged(to: .poweredOn)
            XCTAssertEqual(radio.connects, 2)
            strap.disconnect()
        }
    }

    func testConnectInsideOnDisconnectWithoutAutoReconnect() {
        let (strap, radio) = linked()
        strap.autoReconnect = false
        strap.onDisconnect = { [strapA] _ in strap.connect(to: strapA) }
        drop(strap, radio, after: 60)
        XCTAssertEqual(strap.phase, .connecting)
        XCTAssertEqual(radio.connects, 2)
        strap.onDisconnect = nil
        strap.disconnect()
    }

    func testDisconnectInsideOnDisconnectAfterAFailedConnect() {
        let (strap, radio) = connecting()
        strap.onDisconnect = { _ in strap.disconnect() }
        strap.connectFailed(nil)
        XCTAssertEqual(strap.phase, .disconnected, "not failed, not reconnecting")
        XCTAssertEqual(radio.connects, 1)
    }

    func testConnectFromTheHistoryEventOfADisconnect() {
        let (strap, _) = linked()
        let session = strap.syncHistory()
        session.onEvent = { [strapB] event in
            if case .linkDropped = event { strap.connect(to: strapB) }
        }
        strap.disconnect()
        XCTAssertEqual(strap.phase, .connecting, "the later call wins")
        strap.disconnect()
    }

    func testDisconnectInsideThePhaseCallback() {
        let (strap, radio) = connecting()
        strap.onPhase = { if $0 == .connected { strap.disconnect() } }
        strap.linkCameUp(restored: false)
        XCTAssertEqual(strap.phase, .disconnected)
        XCTAssertNil(strap.linkUpAt)
        XCTAssertNil(strap.helloTimer)
        XCTAssertFalse(radio.isOpen)
    }

    // MARK: Bluetooth power

    func testBluetoothOffIsOneDropAndOnConnectsAgain() {
        let (strap, radio) = linked()
        let session = strap.syncHistory()
        var drops = 0, states: [CBManagerState] = []
        strap.onDisconnect = { _ in drops += 1 }
        strap.onPowerChange = { states.append($0) }
        strap.bluetoothChanged(to: .poweredOff)
        XCTAssertEqual(drops, 1)
        XCTAssertTrue(session.finished)
        XCTAssertNil(strap.linkUpAt)
        XCTAssertFalse(strap.helloSent)
        XCTAssertEqual(strap.phase, .connecting, "waiting for Bluetooth")
        // iOS sends the callback after all.
        strap.linkDropped(CBError(.peripheralDisconnected))
        XCTAssertEqual(drops, 1)
        XCTAssertEqual(radio.connects, 1)
        strap.bluetoothChanged(to: .poweredOn)
        XCTAssertEqual(radio.connects, 2)
        XCTAssertEqual(states, [.poweredOff, .poweredOn])
        strap.disconnect()
    }

    func testPowerReturningEndsTheCooldown() {
        let (strap, radio) = linked()
        drop(strap, radio, after: 5)
        let generation = strap.connectionGeneration
        strap.bluetoothChanged(to: .poweredOff)
        strap.bluetoothChanged(to: .poweredOn)
        XCTAssertEqual(radio.connects, 2)
        linkUp(strap, radio)
        strap.endCooldown(generation: generation)   // the old timer
        XCTAssertEqual(radio.connects, 2)
        XCTAssertEqual(strap.phase, .connected)
        XCTAssertTrue(strap.helloSent, "the live link was not reset")
        strap.disconnect()
    }

    func testPowerOnDoesNotReviveAFinishedLink() {
        let (strap, radio) = linked()
        strap.autoReconnect = false
        strap.bluetoothChanged(to: .poweredOff)
        XCTAssertEqual(strap.phase, .disconnected)
        strap.bluetoothChanged(to: .poweredOn)
        XCTAssertEqual(radio.connects, 1)
        XCTAssertEqual(strap.phase, .disconnected)
    }

    func testAnAttemptWaitsForBluetoothAlsoWithoutAutoReconnect() {
        let (strap, radio) = connecting()
        strap.autoReconnect = false
        strap.bluetoothChanged(to: .poweredOff)
        strap.connectFailed(nil)
        XCTAssertEqual(strap.phase, .connecting)
        strap.bluetoothChanged(to: .poweredOn)
        XCTAssertEqual(radio.connects, 2)
        strap.disconnect()
    }

    func testBluetoothNotAllowedIsAFailureThatConnectCanLeave() {
        let strap = Strap(), radio = FakeRadio()
        radio.strap = strap
        strap.testRadio = radio
        strap.connect(to: strapA)
        strap.bluetoothChanged(to: .unauthorized)
        XCTAssertTrue(strap.phase.isFailed)
        strap.connect(to: strapA)
        XCTAssertTrue(strap.phase.isFailed, "still not allowed, and it says so")
        strap.bluetoothChanged(to: .poweredOn)
        XCTAssertEqual(strap.phase, .connecting)
        XCTAssertEqual(radio.connects, 1)
        strap.disconnect()
    }

    /// The drop is to be repaired only while autoReconnect is on, also when
    /// that changes while Bluetooth is off.
    func testAutoReconnectSwitchedOffWhileBluetoothIsOff() {
        for asksAgain in [false, true] {
            let (strap, radio) = linked()
            strap.bluetoothChanged(to: .poweredOff)
            strap.autoReconnect = false
            if asksAgain { strap.connect(to: strapA) }
            strap.bluetoothChanged(to: .poweredOn)
            XCTAssertEqual(radio.connects, asksAgain ? 2 : 1)
            XCTAssertEqual(strap.phase, asksAgain ? .connecting : .disconnected)
            XCTAssertEqual(strap.wantsLink, asksAgain)
            strap.disconnect()
        }
    }

    func testAutoReconnectSwitchedOffBeforeBluetoothGoesOff() {
        let (strap, radio) = linked()
        drop(strap, radio, after: 60)
        strap.autoReconnect = false
        strap.bluetoothChanged(to: .poweredOff)
        XCTAssertEqual(strap.phase, .disconnected)
        strap.bluetoothChanged(to: .poweredOn)
        XCTAssertEqual(radio.connects, 2, "the first and the pending one, no third")
    }

    /// iOS reports the drop only after Bluetooth is back and the new connect
    /// is out.
    func testALateDropCallbackIsNotAFailureOfTheNewAttempt() {
        for linkWasUp in [true, false] {
            let (strap, radio) = linkWasUp ? linked() : connecting()
            strap.bluetoothChanged(to: .poweredOff)
            strap.bluetoothChanged(to: .poweredOn)
            var drops = 0
            strap.onDisconnect = { _ in drops += 1 }
            strap.linkDropped(CBError(.peripheralDisconnected))
            XCTAssertEqual(drops, 0)
            XCTAssertEqual(strap.phase, .connecting)
            XCTAssertNotNil(strap.connectIssuedAt, "an attempt is still pending")
            strap.connectFailed(nil)   // a real one
            XCTAssertEqual(drops, 1)
            XCTAssertEqual(strap.phase, .reconnecting(after: 30))
            XCTAssertEqual(radio.connects, 3)
            strap.disconnect()
        }
    }

    func testConnectInsideOnPowerChangeLooksForTheStrapOnce() {
        let (strap, radio) = linked()
        strap.autoReconnect = false
        strap.bluetoothChanged(to: .poweredOff)
        radio.knowsStrap = false   // a scan, so no connect is pending yet
        strap.onPowerChange = { [strapA] _ in strap.connect(to: strapA) }
        strap.bluetoothChanged(to: .poweredOn)
        XCTAssertEqual(radio.finds, 2, "once at the start, once now")
        strap.disconnect()
    }

    func testDisconnectInsideTheConnectingPhaseAtPowerOn() {
        let strap = Strap(), radio = FakeRadio()
        radio.strap = strap
        strap.testRadio = radio
        strap.connect(to: strapA)
        strap.bluetoothChanged(to: .unauthorized)
        strap.onPhase = { if $0 == .connecting { strap.disconnect() } }
        strap.bluetoothChanged(to: .poweredOn)
        XCTAssertEqual(strap.phase, .disconnected)
        XCTAssertEqual(radio.finds, 0)
    }

    // MARK: Renewing a link

    /// A link that has been up long enough to renew.
    private func settled() -> (Strap, FakeRadio) {
        let (strap, radio) = linked()
        strap.linkUpAt = .now - .seconds(60)
        return (strap, radio)
    }

    func testRenewingConnectsOnlyOnceTheOldLinkIsGone() {
        let (strap, radio) = settled()
        var phases: [Strap.ConnectionPhase] = [], problems: [Strap.LinkProblem] = [], drops = 0
        strap.onPhase = { phases.append($0) }
        strap.onLinkProblem = { problems.append($0) }
        strap.onDisconnect = { _ in drops += 1 }
        XCTAssertTrue(strap.renewLink())
        XCTAssertEqual(radio.cancels, 1)
        XCTAssertFalse(strap.renewLink(), "one at a time")

        // The app let go, but the system still holds the link: connecting now
        // would only hand the same one back.
        radio.radioLinkIsGone = false
        strap.linkDropped(nil)
        XCTAssertEqual(radio.connects, 1)
        radio.radioLinkIsGone = true
        strap.checkRenewal(generation: strap.connectionGeneration)
        XCTAssertEqual(radio.connects, 2)
        XCTAssertNil(strap.renewal)
        XCTAssertNil(strap.cooldownHold)

        radio.canWrite = false
        linkUp(strap, radio)
        XCTAssertEqual(phases, [.connecting, .connected])
        XCTAssertEqual(radio.hellos, 2)
        XCTAssertEqual(problems, [])
        XCTAssertEqual(drops, 0, "the app asked for it")
        strap.disconnect()
    }

    /// Gone from the list, but no word yet that our own link was dropped.
    func testRenewingWaitsForTheDropItself() {
        let (strap, radio) = settled()
        strap.renewLink()
        strap.checkRenewal(generation: strap.connectionGeneration)
        XCTAssertEqual(radio.connects, 1)
        strap.linkDropped(nil)
        XCTAssertEqual(radio.connects, 2)
        strap.disconnect()
    }

    func testRenewingLooksAgainByItself() async throws {
        let (strap, radio) = settled()
        radio.radioLinkIsGone = false
        strap.renewLink()
        strap.linkDropped(nil)
        try await Task.sleep(for: .seconds(0.8))
        XCTAssertEqual(radio.connects, 1)
        radio.radioLinkIsGone = true
        for _ in 0..<40 where radio.connects == 1 { try await Task.sleep(for: .seconds(0.1)) }
        XCTAssertEqual(radio.connects, 2)
        strap.disconnect()
    }

    /// Something else holds the link, or iOS wants to suspend the app: a
    /// connect has to be pending then, and the app hears that it may be the
    /// same link.
    func testALinkThatWillNotGoIsReported() throws {
        for suspended in [false, true] {
            let (strap, radio) = settled()
            var problems: [Strap.LinkProblem] = []
            strap.onLinkProblem = { problems.append($0) }
            radio.radioLinkIsGone = false
            strap.renewLink()
            strap.linkDropped(nil)
            let generation = strap.connectionGeneration
            if suspended {
                strap.endRenewal(generation: generation)
            } else {
                strap.renewal = Strap.Renewal(startedAt: .now - .seconds(11), dropSeen: true)
                strap.checkRenewal(generation: generation)
            }
            XCTAssertEqual(radio.connects, 2)
            XCTAssertEqual(strap.phase, .connecting)
            strap.endRenewal(generation: generation)
            XCTAssertEqual(radio.connects, 2, "once")
            linkUp(strap, radio)
            XCTAssertEqual(problems, [.linkNotRenewed])
            drop(strap, radio, after: 60)
            linkUp(strap, radio)
            XCTAssertEqual(problems.count, 1, "said once")
            strap.disconnect()
        }
    }

    /// The connect went out before the system said the old link was dropped.
    func testALateDropAfterARenewalIsNotAFailure() {
        let (strap, radio) = settled()
        var drops = 0
        strap.onDisconnect = { _ in drops += 1 }
        strap.renewLink()
        strap.endRenewal(generation: strap.connectionGeneration)
        XCTAssertEqual(radio.connects, 2)
        strap.linkDropped(nil)
        XCTAssertEqual(strap.phase, .connecting, "no cooldown")
        XCTAssertEqual(radio.connects, 3)
        XCTAssertEqual(drops, 0)
        var problems: [Strap.LinkProblem] = []
        strap.onLinkProblem = { problems.append($0) }
        linkUp(strap, radio)
        XCTAssertEqual(problems, [], "the old link was gone after all")
        strap.disconnect()
    }

    func testRenewingIsRefusedWhenItWouldDoHarm() {
        let (fresh, freshRadio) = linked()
        XCTAssertFalse(fresh.renewLink(), "a link this young is left alone")
        XCTAssertEqual(freshRadio.cancels, 0)
        fresh.disconnect()
        XCTAssertFalse(fresh.renewLink(), "there is no link")

        let (strap, radio) = settled()
        let session = strap.syncHistory()
        XCTAssertFalse(strap.renewLink())
        session.abort()
        strap.controlEcg(.start)
        XCTAssertFalse(strap.renewLink())
        XCTAssertEqual(radio.cancels, 0)
        XCTAssertEqual(strap.phase, .connected)
        strap.controlEcg(.stop)
        XCTAssertTrue(strap.renewLink())
        strap.disconnect()
    }

    func testAnEcgThatEndedWithItsLinkDoesNotBlockTheNextRenewal() {
        let (strap, radio) = settled()
        strap.controlEcg(.start)
        drop(strap, radio, after: 60)
        linkUp(strap, radio)
        strap.linkUpAt = .now - .seconds(60)
        XCTAssertTrue(strap.renewLink())
        strap.disconnect()
    }

    func testDisconnectDuringARenewalEndsIt() {
        let (strap, radio) = settled()
        strap.renewLink()
        let generation = strap.connectionGeneration
        strap.disconnect()
        strap.linkDropped(nil)
        strap.endRenewal(generation: generation)
        XCTAssertEqual(strap.phase, .disconnected)
        XCTAssertEqual(radio.connects, 1)
        XCTAssertNil(strap.cooldownHold)

        // The same from inside the callback of the renewal itself.
        let (other, otherRadio) = settled()
        other.onPhase = { if $0 == .connecting { other.disconnect() } }
        other.renewLink()
        XCTAssertEqual(other.phase, .disconnected)
        XCTAssertNil(other.renewal)
        XCTAssertEqual(otherRadio.connects, 1)
    }

    func testBluetoothGoingOffDuringARenewal() {
        let (strap, radio) = settled()
        var problems: [Strap.LinkProblem] = []
        strap.onLinkProblem = { problems.append($0) }
        strap.renewLink()
        strap.bluetoothChanged(to: .poweredOff)
        XCTAssertNil(strap.renewal)
        XCTAssertEqual(strap.phase, .connecting)
        strap.bluetoothChanged(to: .poweredOn)
        XCTAssertEqual(radio.connects, 2)
        linkUp(strap, radio)
        XCTAssertEqual(problems, [])
        strap.disconnect()
    }

    func testRenewingWorksWithoutAutoReconnect() {
        let (strap, radio) = settled()
        strap.autoReconnect = false
        strap.renewLink()
        strap.linkDropped(nil)
        XCTAssertEqual(radio.connects, 2)
        XCTAssertEqual(strap.phase, .connecting)
        strap.disconnect()
    }

    // MARK: The stuck-connect watchdog

    func testAStalledAttemptIsIssuedAnewAndItsCancelIsNotADrop() {
        let (strap, radio) = connecting()
        var drops = 0
        strap.onDisconnect = { _ in drops += 1 }
        strap.connectIssuedAt = .now - .seconds(601)
        strap.connectWatchdogFired()
        XCTAssertEqual(radio.cancels, 1)
        XCTAssertEqual(radio.connects, 2)
        strap.linkDropped(nil)   // the answer to our own cancel
        XCTAssertEqual(drops, 0)
        XCTAssertEqual(radio.connects, 3)
        strap.connectFailed(nil)   // a real one
        XCTAssertEqual(drops, 1)
        XCTAssertEqual(strap.phase, .reconnecting(after: 30))
        strap.disconnect()
    }
}
