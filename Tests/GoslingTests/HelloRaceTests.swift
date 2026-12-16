import XCTest
@testable import Gosling

/// The restored-link hello race: when iOS relaunches an app onto a strap
/// link that is still connected, the strap's hello reply can arrive before
/// the command characteristic is discovered. Reporting it then let the app
/// send its handshake into a channel that dropped every write. The hello
/// must be ignored (and logged) until the channel exists; the client hello
/// sent by sendHelloIfReady() once writeChar is set gets a fresh reply.
@MainActor
final class HelloRaceTests: XCTestCase {
    /// The SUCCESS hello reply from the bundled fixture, byte for byte:
    /// a well-formed response the parser recognises as hello.
    private func helloReplyBytes() throws -> [UInt8] {
        let fixture = try Fixture.bundled("hello-session-20261213")
        return fixture.events[2].rawBytes
    }

    func testHelloWithNoWriteChannelDoesNotFireOnHello() throws {
        let strap = Strap()
        var helloCount = 0
        var frameCount = 0
        var logLines: [String] = []
        strap.onHello = { _ in helloCount += 1 }
        strap.onFrame = { _ in frameCount += 1 }
        strap.onLog = { logLines.append($0) }

        strap.ingestFrameBytes(try helloReplyBytes())

        XCTAssertEqual(helloCount, 0,
                       "a hello with no command channel must not be reported: the app's handshake writes would be dropped")
        XCTAssertEqual(frameCount, 0,
                       "the hello frame is consumed by the hello branch, it must not also reach onFrame")
        XCTAssertFalse(strap.clockedThisLink,
                       "an ignored hello must not claim the auto clock either")
        XCTAssertTrue(logLines.contains { $0.contains("before the command channel was ready") },
                      "the ignore is logged, not silent: \(logLines)")
    }
}