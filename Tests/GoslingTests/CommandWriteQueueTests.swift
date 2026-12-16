import XCTest
@testable import Gosling

/// ``CommandWriteQueue`` is the fix for issue #3: the write callback used to
/// re-send the last command on EVERY acknowledgement, so a burst wrote the
/// last payload repeatedly. The queue matches each callback to its own
/// payload and retries only a refused one.
final class CommandWriteQueueTests: XCTestCase {
    /// Three payloads sent, three accepted completions: each returns nil,
    /// and the queue ends empty.
    func testAcceptedCompletionsReturnNilAndDrainTheQueue() {
        var queue = CommandWriteQueue()
        queue.sent(Data([0xAA]))
        queue.sent(Data([0xBB]))
        queue.sent(Data([0xCC]))
        XCTAssertNil(queue.completed(refused: false))
        XCTAssertNil(queue.completed(refused: false))
        XCTAssertNil(queue.completed(refused: false))
        // Nothing left: a refused completion on the drained queue returns
        // nil, which only holds because no payload survives.
        XCTAssertNil(queue.completed(refused: true))
    }

    /// Three sent, the second refused: completions come back in SEND order,
    /// so the refused completion returns payload 2, not payload 3.
    func testRefusedCompletionReturnsThatPayloadInSendOrder() {
        var queue = CommandWriteQueue()
        let first = Data([0x11])
        let second = Data([0x22])
        let third = Data([0x33])
        queue.sent(first)
        queue.sent(second)
        queue.sent(third)
        XCTAssertNil(queue.completed(refused: false))
        XCTAssertEqual(queue.completed(refused: true), second)
        XCTAssertNil(queue.completed(refused: false))
    }

    /// A completion on an empty queue returns nil instead of trapping.
    func testCompletionOnEmptyQueueReturnsNil() {
        var queue = CommandWriteQueue()
        XCTAssertNil(queue.completed(refused: false))
        XCTAssertNil(queue.completed(refused: true))
    }

    /// ``CommandWriteQueue/reset()`` empties the queue, so payloads from a
    /// torn-down link are never retried.
    func testResetEmptiesTheQueue() {
        var queue = CommandWriteQueue()
        queue.sent(Data([0xAA]))
        queue.sent(Data([0xBB]))
        queue.reset()
        XCTAssertNil(queue.completed(refused: true))
    }
}