import XCTest
@testable import Gosling

/// ``CommandWriteQueue``: one command under way at a time, and only a refused
/// one is sent again (issue #3: every callback used to re-send the last one).
final class CommandWriteQueueTests: XCTestCase {
    private let a = Data([0x14]), b = Data([0x22]), c = Data([0x16])

    func testOnlyOneWriteIsUnderWay() {
        var queue = CommandWriteQueue()
        XCTAssertEqual(queue.add(a), a, "nothing under way: write it now")
        XCTAssertNil(queue.add(b), "waits for the answer to the first")
        XCTAssertNil(queue.add(c))
        XCTAssertEqual(queue.answered(refused: false), .init(retry: nil, next: b))
        XCTAssertEqual(queue.answered(refused: false), .init(retry: nil, next: c))
        XCTAssertEqual(queue.answered(refused: false), .init(retry: nil, next: nil))
        XCTAssertEqual(queue.add(a), a, "drained: the next one goes out at once again")
    }

    /// The history sequence with its first write refused: the retry has to go
    /// out before the second command, or the strap sees them out of order.
    func testARefusedWriteIsRetriedBeforeTheNextCommand() {
        var queue = CommandWriteQueue()
        var wire: [Data] = []
        for payload in [a, b, c] {
            if let now = queue.add(payload) { wire.append(now) }
        }
        XCTAssertEqual(wire, [a], "nothing may overtake the write that can still be refused")
        for refused in [true, false, false] {
            let answer = queue.answered(refused: refused)
            wire += [answer.retry, answer.next].compactMap { $0 }
        }
        XCTAssertEqual(wire, [a, a, b, c])
    }

    func testAnAnswerWithNothingUnderWayDoesNothing() {
        var queue = CommandWriteQueue()
        XCTAssertEqual(queue.answered(refused: true), .init())
    }

    func testTheHelloGoesAheadOfWaitingCommands() {
        var queue = CommandWriteQueue()
        _ = queue.add(a)
        _ = queue.add(b)
        XCTAssertNil(queue.add(c, first: true))
        XCTAssertEqual(queue.answered(refused: false).next, c)
        XCTAssertTrue(queue.contains(c), "under way still counts")
        XCTAssertEqual(queue.answered(refused: false).next, b)
        XCTAssertFalse(queue.contains(c))
    }

    /// The answer never comes: the rest goes out, and asks for no answers.
    func testTheDeadlineReleasesTheRestWithoutASecondCopy() {
        var queue = CommandWriteQueue()
        _ = queue.add(a)
        _ = queue.add(b)
        _ = queue.add(c)
        XCTAssertEqual(queue.deadlinePassed(), [b, c])
        XCTAssertFalse(queue.asksForAnswers)
        XCTAssertEqual(queue.add(a), a, "nothing waits any more")
        XCTAssertEqual(queue.deadlinePassed(), [])
    }

    /// Late or not, the answer belongs to the write that was given up.
    func testALateAnswerTouchesNoLaterCommand() {
        for refused in [true, false] {
            var queue = CommandWriteQueue()
            _ = queue.add(a)
            _ = queue.deadlinePassed()
            _ = queue.add(b)
            XCTAssertEqual(queue.answered(refused: refused), .init(), "no retry, of either")
            XCTAssertTrue(queue.asksForAnswers, "the link answers again")
            XCTAssertEqual(queue.add(b), b)
            XCTAssertEqual(queue.answered(refused: true), .init(retry: b, next: nil))
        }
    }

    func testOnlyAWaitingPayloadCanBeWithdrawn() {
        var queue = CommandWriteQueue()
        _ = queue.add(a)
        _ = queue.add(b)
        XCTAssertFalse(queue.withdraw(a), "under way already")
        XCTAssertTrue(queue.withdraw(b))
        XCTAssertEqual(queue.answered(refused: false), .init())
    }

    func testResetForgetsEverything() {
        var queue = CommandWriteQueue()
        _ = queue.add(a)
        _ = queue.add(b)
        queue.reset()
        XCTAssertEqual(queue.answered(refused: true), .init(), "nothing of a dead link is retried")
        XCTAssertEqual(queue.add(c), c)
    }
}
