import Foundation

/// The payloads written `.withResponse` to the strap's command
/// characteristic, in write order. CoreBluetooth reports `.withResponse`
/// writes in the order they were sent, so the oldest pending payload is
/// the one a write callback is about. Only a REFUSED payload is ever sent
/// again (issue #3: the previous single-slot version re-sent the last
/// command on every callback, including the successful ones).
struct CommandWriteQueue {
    private var payloads: [Data] = []

    /// Records one payload as sent, with its write acknowledgement still
    /// pending.
    mutating func sent(_ payload: Data) {
        payloads.append(payload)
    }

    /// Completes the oldest pending write, in send order. Returns that
    /// payload when the write was REFUSED, for the caller to retry
    /// fire-and-forget with `.withoutResponse`; returns nil when the write
    /// was accepted (nothing to retry) or the queue was already empty.
    mutating func completed(refused: Bool) -> Data? {
        guard !payloads.isEmpty else { return nil }
        let oldest = payloads.removeFirst()
        return refused ? oldest : nil
    }

    /// Empties the queue. Called wherever a link is torn down or replaced,
    /// so payloads from a dead link are never retried onto the next one.
    mutating func reset() {
        payloads = []
    }
}