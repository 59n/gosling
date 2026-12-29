/// Rebuilds whole frames from the pieces Bluetooth delivers.
///
/// One notification carries at most about 244 bytes. A longer frame, such as
/// the 1,584-byte ``RawEcgRecord``, arrives as several notifications on one
/// characteristic. Feed every notification of that characteristic to
/// ``consume(_:)`` in the order it arrived; it returns the frames that are
/// now whole.
///
/// ```swift
/// var accumulator = FrameAccumulator()          // one per characteristic
/// for bytes in accumulator.consume(notification) {
///     if let frame = Frame(bytes) { handle(frame) }
/// }
/// ```
///
/// ``Strap`` does this for you. Use the type directly only when you read the
/// characteristics yourself.
///
/// # How a frame is recognised
///
/// A frame starts with `AA 01`, has a length that fits
/// ``maxFrameBytes``, and its header CRC16 matches. A payload may contain
/// `AA` anywhere, so the start byte alone proves nothing. A frame is
/// returned only when its CRC32 matches as well.
///
/// # When bytes were lost
///
/// If a fragment goes missing, the bytes of the next frames fill the gap and
/// the CRC32 fails. The declared length is then not trusted: the search for
/// the next header goes on right behind the failed one, so the intact frames
/// that slid into the gap are still found.
///
/// Use one accumulator per characteristic, and a new one for each
/// connection: half a frame from an old link must not join a new one.
public struct FrameAccumulator {
    /// The longest frame accepted, in bytes. A header that declares more is
    /// treated as noise. The longest one Gosling knows, ``OpticalRecord``,
    /// has 2,140.
    public static let maxFrameBytes = 8192

    /// The bytes of a frame that has started and is not whole yet. Empty
    /// when everything received so far has been dealt with.
    public private(set) var pending: [UInt8] = []

    /// How many bytes the last notification brought.
    private var lastArrival = 0
    /// Whether the bytes in the buffer were already reported as unclear.
    private var doubtTaken = false

    /// Creates an empty accumulator.
    public init() {}

    /// Adds one notification and returns the frames that are now whole, in
    /// order.
    ///
    /// Every returned array is one frame, both checksums checked. Bytes that
    /// belong to no intact frame are left out.
    public mutating func consume(_ data: some Sequence<UInt8>) -> [[UInt8]] {
        receive(data).compactMap { piece in
            if case .frame(let bytes) = piece { return bytes }
            return nil
        }
    }

    /// What came out of the byte stream. The pieces joined together, plus
    /// ``pending``, are exactly the bytes that went in.
    enum Piece: Equatable, Sendable {
        /// One frame, both checksums right.
        case frame([UInt8])
        /// Bytes that belong to no intact frame.
        case damage([UInt8])

        var bytes: [UInt8] {
            switch self {
            case .frame(let bytes), .damage(let bytes): return bytes
            }
        }
    }

    /// Like ``consume(_:)``, but also returns the damaged bytes, each in its
    /// place between the frames.
    mutating func receive(_ data: some Sequence<UInt8>) -> [Piece] {
        let before = pending.count
        pending.append(contentsOf: data)
        if pending.count > before {
            lastArrival = pending.count - before
            doubtTaken = false
        }
        return split(waitForMore: true)
    }

    /// Stops waiting for the rest of an unfinished frame. Its bytes come out
    /// as damage, and the intact frames that were held up behind it come out
    /// as frames. ``pending`` is empty afterwards.
    ///
    /// Only for when no more bytes are expected: a frame whose rest was still
    /// on its way is broken by this.
    mutating func flush() -> [Piece] {
        split(waitForMore: false)
    }

    /// What ``pending`` may be hiding.
    enum Remainder: Equatable, Sendable {
        /// The buffer is empty.
        case nothing
        /// The first part of one frame that is not history.
        case otherFrame
        /// Too little to tell: a frame whose type has not arrived, or the
        /// first part of another frame followed by a notification of a few
        /// bytes that may be the start of a next header.
        case unclear
        /// An unfinished frame of the history download, or a frame of any type
        /// that is held up behind an unfinished one.
        case mayHoldHistory
    }

    /// What an unfinished frame in the buffer means for a history download.
    var remainder: Remainder {
        guard !pending.isEmpty else { return .nothing }
        // `pending` always begins with an unfinished frame.
        var unclear = true
        if pending.count > Self.headerBytes {
            let type = pending[Self.headerBytes]
            if type == Frame.Kind.data.rawValue || type == Frame.Kind.historyEvent.rawValue { return .mayHoldHistory }
            unclear = false
        }
        for index in pending.indices.dropFirst() {
            switch start(at: index) {
            case .nothing: continue
            case .unfinished where pending.count - index < Self.headerBytes:
                // Too short to check. The strap starts a frame in a new
                // notification, so anywhere else this is a payload byte that
                // happens to look like a start.
                if index == pending.count - lastArrival { unclear = true }
            default: return .mayHoldHistory
            }
        }
        return unclear ? .unclear : .otherFrame
    }

    /// Whether ``remainder`` is `.unclear`: true once, until more bytes arrive.
    mutating func takeDoubt() -> Bool {
        guard !doubtTaken, remainder == .unclear else { return false }
        doubtTaken = true
        return true
    }

    /// What starts at one position of the buffer.
    private enum Start {
        /// An intact frame of this many bytes.
        case intact(Int)
        /// A good header whose CRC32 does not match.
        case broken
        /// The beginning of a frame that is not all here.
        case unfinished
        /// No frame starts here.
        case nothing
    }

    private static let headerBytes = 8
    /// A header, then at least the CRC32.
    private static let minFrameBytes = 12

    private func start(at index: Int) -> Start {
        guard pending[index] == Frame.startOfFrame else { return .nothing }
        let available = pending.count - index
        guard available > 1 else { return .unfinished }
        guard pending[index + 1] == Frame.revision else { return .nothing }
        guard available >= Self.headerBytes else { return .unfinished }
        guard Frame.crc16Modbus(pending[index..<(index + 6)]) == Frame.le16(pending, index + 6) else {
            return .nothing
        }
        let total = Int(Frame.le16(pending, index + 2)) + Self.headerBytes
        guard (Self.minFrameBytes...Self.maxFrameBytes).contains(total) else { return .nothing }
        guard available >= total else { return .unfinished }
        let crcAt = index + total - 4
        let payload = pending[(index + Self.headerBytes)..<crcAt]
        return Frame.crc32(payload) == Frame.le32(pending, crcAt) ? .intact(total) : .broken
    }

    /// Walks the buffer once and takes out everything that is decided.
    private mutating func split(waitForMore: Bool) -> [Piece] {
        var pieces: [Piece] = []
        var damageFrom = 0
        var index = 0

        func closeDamage(_ buffer: [UInt8]) {
            if damageFrom < index { pieces.append(.damage(Array(buffer[damageFrom..<index]))) }
        }

        walk: while index < pending.count {
            switch start(at: index) {
            case .intact(let length):
                closeDamage(pending)
                pieces.append(.frame(Array(pending[index..<(index + length)])))
                index += length
                damageFrom = index
            case .broken:
                // A new run here, so two broken frames in a row are reported
                // as two.
                closeDamage(pending)
                damageFrom = index
                index += 1
            case .unfinished:
                if waitForMore { break walk }
                index += 1
            case .nothing:
                index += 1
            }
        }
        closeDamage(pending)
        pending.removeFirst(index)
        return pieces
    }
}
