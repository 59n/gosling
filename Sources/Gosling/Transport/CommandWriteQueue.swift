import Foundation

/// The payloads on their way to the strap's command characteristic, one at a
/// time: the next command goes out only after the previous write was answered.
///
/// A refused write is sent again without the write response, BEFORE any later
/// command goes out. Sending everything at once let the later commands
/// overtake the retried one, which breaks sequences whose order matters
/// (0x14, 0x22, 0x16 for history, and the raw stream's arm sequence). Only a
/// REFUSED payload is ever sent again (issue #3: an earlier version re-sent
/// the last command on every callback, also after an accepted write).
///
/// # When an answer never comes
///
/// Waiting for ever would block every later command on the link. After
/// ``answerDeadline`` the write under way is given up, not sent again, and
/// everything after it goes out WITHOUT asking for an answer
/// (``asksForAnswers``). That is on purpose. If the next write asked for one
/// too, a late answer to the first could be taken for its own: a late refusal
/// would then send a command twice, and a late success would hide a real
/// refusal. This way the only answer that can still come belongs to the write
/// that was given up. When it does come, the link evidently answers again, and
/// the next writes ask for answers as before. The price: until then a refused
/// command is not noticed or sent again.
///
/// Pure: it decides, the caller writes.
struct CommandWriteQueue {
    /// What to write after an answer: the refused payload again (without the
    /// write response), then the next waiting one (with it).
    struct Answer: Equatable {
        var retry: Data?
        var next: Data?
    }

    /// Seconds to wait for the answer to a write. A choice, not a measurement:
    /// far longer than a healthy link needs, and well below the 30 seconds
    /// after which a history sync gives up.
    static let answerDeadline: TimeInterval = 5

    /// Whether the next write asks for an answer: false while the answer to a
    /// write that was given up has not come.
    private(set) var asksForAnswers = true

    private var inFlight: Data?
    private var waiting: [Data] = []

    /// Adds one payload. Returns it when it can be written now, nil when it
    /// has to wait for the answer to an earlier write.
    ///
    /// - Parameter first: puts it ahead of everything still waiting. Used for
    ///   the hello, which has to come before any other command.
    mutating func add(_ payload: Data, first: Bool = false) -> Data? {
        guard asksForAnswers else { return payload }
        guard inFlight != nil else {
            inFlight = payload
            return payload
        }
        waiting.insert(payload, at: first ? 0 : waiting.count)
        return nil
    }

    /// The strap answered the write that is under way. Without one, there is
    /// nothing to do and both fields are nil.
    mutating func answered(refused: Bool) -> Answer {
        guard asksForAnswers else {
            // The late answer. Later commands have gone out since, so a
            // refused one is not sent again out of its order.
            asksForAnswers = true
            return Answer()
        }
        guard let done = inFlight else { return Answer() }
        inFlight = waiting.isEmpty ? nil : waiting.removeFirst()
        return Answer(retry: refused ? done : nil, next: inFlight)
    }

    /// The answer to the write under way did not come in time. Returns the
    /// waiting payloads, to be written now, in order, without asking for
    /// answers.
    mutating func deadlinePassed() -> [Data] {
        guard inFlight != nil else { return [] }
        defer { waiting = [] }
        inFlight = nil
        asksForAnswers = false
        return waiting
    }

    /// Takes out a payload that still waits for its turn. Returns whether it
    /// was there; one that is already under way stays.
    mutating func withdraw(_ payload: Data) -> Bool {
        guard let index = waiting.firstIndex(of: payload) else { return false }
        waiting.remove(at: index)
        return true
    }

    /// Whether this payload still waits, for its turn or for its answer.
    func contains(_ payload: Data) -> Bool {
        inFlight == payload || waiting.contains(payload)
    }

    /// Empties the queue. Called wherever a link is torn down or replaced,
    /// so payloads from a dead link never reach the next one.
    mutating func reset() {
        self = CommandWriteQueue()
    }
}
