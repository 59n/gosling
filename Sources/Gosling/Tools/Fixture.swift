import Foundation

/// One event from a recorded session: a frame written to the strap (`tx`) or
/// received from it (`rx`), plus whatever the session tool noted about it.
public struct FixtureEvent: Codable, Equatable, Sendable {
    /// Whether the frame went to the strap, came from it, or is a line of
    /// debug-console text (console sessions have no frames).
    public enum Direction: String, Codable, Sendable {
        /// Written to the strap by the client.
        case tx
        /// Received from the strap.
        case rx
        /// A line of debug-console text, received over the console channel.
        case console
    }

    /// Which way the frame traveled.
    public let direction: Direction

    /// The command byte, as seen in the session log (e.g. `"0x91"`). Nil when
    /// the log line carried no command annotation.
    public let cmd: String?

    /// The frame's raw bytes as a space-separated hex string, exactly as the
    /// session log printed them. This is the golden part: byte-for-byte what
    /// the strap actually sent. Nil on console events, which carry text, not
    /// frames.
    public let frame: String?

    /// The text of a console event: what the debug console said, exactly as
    /// the session log printed it. Nil on frame events.
    public let text: String?

    /// A note from the session tool or the person running it (e.g. "hello serial
    /// decoded", "strap is back, reconnecting"). Nil when there was none.
    public let note: String?

    /// The frame's raw bytes, parsed from the hex string. Empty on console
    /// events.
    public var rawBytes: [UInt8] {
        guard let frame else { return [] }
        return frame.split(whereSeparator: { $0 == " " || $0 == "\n" || $0 == "\t" })
            .compactMap { UInt8($0, radix: 16) }
    }

    /// The event's bytes as a parsed ``Frame``, or nil for console events and
    /// for hex that is malformed or fails a CRC.
    public var parsedFrame: Frame? {
        guard frame != nil else { return nil }
        return Frame(rawBytes)
    }
}

/// What the strap told us about itself in a session: identity, firmware,
/// battery, lock state. Everything here came out of a hello reply.
public struct StrapInfo: Codable, Equatable, Sendable {
    /// The strap's serial, as printed by the hello reply.
    public let serial: String

    /// The firmware version the strap reported (e.g. `"50.44.1.0"`).
    public let firmware: String

    /// Battery percentage at the time of the session, if reported.
    public let batteryPercent: Double?

    /// Whether the strap reported itself LOCKED or UNLOCKED. A LOCKED
    /// strap answers the hello and refuses history and live streams; an
    /// UNLOCKED one serves them.
    public let locked: Bool
}

/// A golden capture: one recorded session, byte for byte.
///
/// Fixtures are the harness's testability story. An app dev can build and
/// test against a fixture without owning a strap, and every claim the
/// harness makes is checkable against the capture it came from.
public struct Fixture: Codable, Equatable, Sendable {
    /// When the session was taken, as printed in the log header.
    public let session: String

    /// What the strap said about itself, when the session got that far.
    public let strap: StrapInfo?

    /// The recorded events, in order.
    public let events: [FixtureEvent]

    /// Loads a fixture from a file on disk.
    public static func load(from url: URL) throws -> Fixture {
        let data = try Data(contentsOf: url)
        return try JSONDecoder().decode(Fixture.self, from: data)
    }

    /// Loads a fixture that ships with the package, by name (no extension).
    /// The demo fixture `hello-session-20261213` is always bundled, so the
    /// simulator works out of the box.
    public static func bundled(_ name: String) throws -> Fixture {
        guard let url = Bundle.module.url(
            forResource: name,
            withExtension: "json",
            subdirectory: "Fixtures"
        ) else {
            throw FixtureError.notBundled(name)
        }
        return try load(from: url)
    }

    /// Loads a fixture if it exists anywhere: the bundled copy first, then
    /// the package's gitignored `PrivateFixtures/` folder, where real
    /// captures (the ones carrying wearer health data) live in the private
    /// tree. Returns nil when neither has it, so a golden test can
    /// `throw XCTSkip` instead of failing on a clone without the captures.
    public static func bundledOrPrivate(_ name: String) throws -> Fixture? {
        if let url = Bundle.module.url(
            forResource: name,
            withExtension: "json",
            subdirectory: "Fixtures"
        ) {
            return try load(from: url)
        }
        let privateURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // Sources/Gosling/Tools
            .deletingLastPathComponent()   // Sources/Gosling
            .deletingLastPathComponent()   // Sources
            .deletingLastPathComponent()   // package root
            .appendingPathComponent("PrivateFixtures")
            .appendingPathComponent("\(name).json")
        guard FileManager.default.fileExists(atPath: privateURL.path) else { return nil }
        return try load(from: privateURL)
    }
}

/// Why a fixture could not be loaded.
public enum FixtureError: Error, Equatable {
    /// No fixture with that name ships with the package.
    case notBundled(String)
}