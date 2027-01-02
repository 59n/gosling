import Foundation

/// A place in the strap's history storage.
///
/// The strap keeps its history in a ring of pages and remembers up to where
/// it has been read and acked. That place is its bookmark: every download
/// starts there. ``HistorySync/bookmark`` holds the one a session found.
public struct HistoryBookmark: Hashable, Codable, Sendable {
    /// The page in the ring.
    public let page: UInt32
    /// How many times the ring had been written full.
    public let lap: UInt32

    /// Creates a bookmark from values you saved earlier.
    public init(page: UInt32, lap: UInt32) {
        self.page = page
        self.lap = lap
    }

    /// From an ack's parameters: `01`, page, lap. Nil when they name no place:
    /// eight times `FF`, the END of a burst without records (see
    /// ``HistoryEvent``).
    init?(ackParams: [UInt8]) {
        guard ackParams.count == 9, ackParams.dropFirst().contains(where: { $0 != 0xFF }) else { return nil }
        self.init(page: Frame.le32(ackParams, 1), lap: Frame.le32(ackParams, 5))
    }

    /// The parameters of an ack (0x17) that names this place.
    var ackParams: [UInt8] {
        [0x01] + [page, lap].flatMap { value in (0..<4).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) } }
    }

    /// Pages since the ring was new.
    func position(capacity: UInt32) -> Int64 { Int64(lap) * Int64(capacity) + Int64(page) }
}

/// What the strap has stored and not yet seen acked, from its reply to
/// GET_DATA_RANGE (0x22). ``HistorySync/range`` holds the one of a download.
///
/// ```
/// offset  size  field
/// 22      4     page being written, LE
/// 26      4     the bookmark's page, LE
/// 30      4     the bookmark's lap, LE
/// 34      4     pages in the ring, LE (131,072)
/// 62      4     unix seconds at the bookmark, LE
/// 70      4     unix seconds of the newest data, LE
/// ```
///
/// Measured on 664 replies of three straps, December 2026. The bookmark
/// equals the last acked END of the log before in 656 of 662. The first
/// record that followed has the time at 62 (median 0 s, 95% within 1 s), and
/// the last one is at most 69 s newer than the time at 70 (median 14 s).
public struct HistoryRange: Equatable, Sendable {
    /// Where the next download starts.
    public let bookmark: HistoryBookmark
    /// The page the strap is writing now.
    public let writePage: UInt32
    /// How many pages the ring has.
    public let capacity: UInt32
    /// When the oldest waiting record was made. Nil when the strap has no
    /// time for it.
    public let oldest: Date?
    /// When the newest data was written. Nil when the strap has no time for
    /// it.
    public let newest: Date?

    /// How many pages wait to be downloaded. A page holds about 14 seconds of
    /// normal history, and less while raw data is stored.
    public var pagesWaiting: Int {
        let ahead = Int(writePage) - Int(bookmark.page)
        return ahead >= 0 ? ahead : ahead + Int(capacity)
    }

    /// Reads the strap's reply. Nil for any other frame, for the "pending"
    /// reply that comes first, and when the numbers can't be right.
    public init?(frame: Frame) {
        guard frame.kind == .response, frame.command == 0x22, let reply = frame.response,
              reply.result == .success,
              let write = reply.le32(9), let page = reply.le32(13), let lap = reply.le32(17),
              let capacity = reply.le32(21), let oldest = reply.le32(49), let newest = reply.le32(57),
              capacity > 0, capacity <= 1 << 24, page < capacity, write < capacity else { return nil }
        func date(_ seconds: UInt32) -> Date? {
            seconds == 0 || seconds == .max ? nil : Date(timeIntervalSince1970: TimeInterval(seconds))
        }
        self.bookmark = HistoryBookmark(page: page, lap: lap)
        self.writePage = write
        self.capacity = capacity
        self.oldest = date(oldest)
        self.newest = date(newest)
    }

    /// Pages from `mark` to the page being written. Negative when `mark` is
    /// further than that.
    func pagesLeft(after mark: HistoryBookmark) -> Int64 {
        bookmark.position(capacity: capacity) + Int64(pagesWaiting) - mark.position(capacity: capacity)
    }

    /// Whether the strap can be put back to `mark`: it is not ahead of the
    /// bookmark, which would free records nobody has read, and the ring has
    /// not been written over it since.
    func canGoBack(to mark: HistoryBookmark) -> Bool {
        mark.page < capacity
            && mark.position(capacity: capacity) <= bookmark.position(capacity: capacity)
            && pagesLeft(after: mark) < Int64(capacity)
    }
}

/// How far a download is. See ``HistorySync/progress``.
public struct HistoryProgress: Equatable, Sendable {
    /// The part that is done, 0 to 1, counted in the strap's pages.
    public let fraction: Double
    /// Seconds of history still to come: from the last record received to the
    /// newest one the strap had when the download began. Not the time the
    /// download still takes, which is far shorter. Nil when the strap gave no
    /// times.
    public let historyLeft: TimeInterval?
}
