@preconcurrency import CoreBluetooth

/// The hello handshake of one link: what to do while the strap has not
/// answered yet. Pure, so every decision runs in `swift test`; ``Strap`` owns
/// the timer and does the writing.
struct HelloHandshake: Equatable {
    /// Seconds to wait for an answer before the next step. A choice, not a
    /// measurement: far longer than a healthy strap needs.
    static let answerTimeout: TimeInterval = 10

    /// How many times the wait may run out on one link. With the first hello
    /// at 0 s, the next ones go out at 10 s and 20 s and the verdict falls at
    /// 30 s.
    static let maxTimeouts = 3

    /// What to do when a wait ran out.
    enum Step: Equatable {
        /// The hello was answered, or the verdict already fell.
        case finished
        /// Start the wait again and send nothing.
        case waitAgain
        /// Send the hello again and wait.
        case askAgain
        /// Subscribe to the strap's channels again, then ask and wait: the
        /// strap refused them for want of a pairing that may exist by now.
        case resubscribeAndAsk
        /// Stop trying. `reportSilence` is false when the app already heard
        /// that pairing is needed, which explains the silence.
        case giveUp(reportSilence: Bool)
    }

    /// The hello revision to ask for. It starts at 3, the one that reports the
    /// lock, and drops to 1 when the strap refuses that.
    private(set) var revision: UInt8 = 3

    private var hellosSent = 0
    private var hellosRefused = 0
    private var timeouts = 0
    private(set) var answered = false
    private var stopped = false
    private var extraAnswers = 0
    private var pairingNeeded = false
    private var pairingReported = false

    /// A hello was handed to the write queue. The count of waits starts at
    /// the first one, so slow discovery does not eat into it.
    mutating func helloSent() {
        hellosSent += 1
        if hellosSent == 1 { timeouts = 0 }
    }

    /// A hello was taken out of the write queue before it went out: no answer
    /// to it can come.
    mutating func helloWithdrawn() {
        hellosSent -= 1
    }

    /// The strap refused a hello that was sent again, after it had answered an
    /// earlier one: no extra answer comes for it.
    mutating func repeatRefused() {
        extraAnswers = max(0, extraAnswers - 1)
    }

    /// The strap answered a hello with a failure. Returns whether to ask again
    /// now with revision 1.
    ///
    /// Firmware 50.41.1.0 refuses revision 3 and answers revision 1 (issue #9,
    /// tried there on a 5.0). Only once per link: a strap that refuses
    /// revision 1 too is asked again by the timer, never in a loop.
    mutating func helloRefused() -> Bool {
        guard hellosSent > hellosRefused else { return false } // none of ours
        hellosRefused += 1
        guard !answered else {
            extraAnswers = max(0, extraAnswers - 1)
            return false
        }
        guard revision != 1 else { return false }
        revision = 1
        return true
    }

    /// A successful hello reply arrived. Returns whether to report it: false
    /// only for the late answers to hellos this handshake sent again itself,
    /// so one slow strap does not start an app's work twice.
    mutating func answerArrived() -> Bool {
        if answered {
            guard extraAnswers > 0 else { return true }
            extraAnswers -= 1
            return false
        }
        answered = true
        extraAnswers = max(0, hellosSent - hellosRefused - 1)
        return true
    }

    /// The strap refused a subscription. Returns whether to report it: a
    /// missing pairing is reported once per link, because the strap refuses
    /// every channel for the same reason.
    mutating func subscriptionRefused(_ refusal: SubscriptionRefusal) -> Bool {
        guard refusal == .pairingNeeded else { return true }
        pairingNeeded = true
        defer { pairingReported = true }
        return !pairingReported
    }

    /// The strap accepted a subscription on its own service.
    mutating func subscriptionAccepted() {
        pairingNeeded = false
    }

    /// Nothing more can be done on this link (its service is unusable).
    mutating func stop() {
        stopped = true
    }

    /// A wait ran out.
    ///
    /// - Parameters:
    ///   - waited: the seconds that really passed.
    ///   - timeout: the seconds the timer was set to. Far more than that means
    ///     the app was suspended: the answer may be waiting to be delivered,
    ///     so this one does not count.
    ///   - historyRunning: a history sync is open. A hello in the middle of it
    ///     stops its data, so none goes out, and a wait in which nothing was
    ///     asked does not count either.
    mutating func waitRanOut(waited: TimeInterval, timeout: TimeInterval, historyRunning: Bool) -> Step {
        guard !answered, !stopped else { return .finished }
        guard waited < timeout * 2, !historyRunning else { return .waitAgain }
        timeouts += 1
        if timeouts >= Self.maxTimeouts {
            stopped = true
            return .giveUp(reportSilence: !pairingNeeded)
        }
        // Also when a later subscription was accepted: another channel may still
        // be refused, and subscribing twice does no harm.
        if pairingReported { return .resubscribeAndAsk }
        return hellosSent == 0 ? .waitAgain : .askAgain
    }
}

/// Why a subscription on the strap's own service failed.
enum SubscriptionRefusal: Equatable {
    /// The link is not encrypted, so the strap wants a pairing first.
    case pairingNeeded
    /// The strap refused it for another reason.
    case refused
    /// Not the strap's answer: the link went away meanwhile, for example.
    case notFromStrap

    init(_ error: Error) {
        let error = error as NSError
        switch (error.domain, error.code) {
        case (CBATTErrorDomain, CBATTError.Code.insufficientEncryption.rawValue),
             (CBATTErrorDomain, CBATTError.Code.insufficientAuthentication.rawValue),
             (CBErrorDomain, CBError.Code.encryptionTimedOut.rawValue),
             (CBErrorDomain, CBError.Code.peerRemovedPairingInformation.rawValue):
            self = .pairingNeeded
        case (CBATTErrorDomain, _):
            self = .refused
        default:
            self = .notFromStrap
        }
    }
}
