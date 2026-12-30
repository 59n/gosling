import XCTest
@testable import Gosling

/// The list of changes exists twice, for GitHub and for the documentation
/// site. These tests keep both the same and up to date with the version.
final class ChangelogTests: XCTestCase {
    private func text(_ path: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
    }

    func testChangelogIsTheSameOnGitHubAndOnTheSite() throws {
        XCTAssertEqual(try text("CHANGELOG.md"), try text("Sources/Gosling/Gosling.docc/WhatsNew.md"),
                       "copy WhatsNew.md over CHANGELOG.md")
    }

    func testNewestSectionIsThisVersion() throws {
        let newest = try text("CHANGELOG.md").split(separator: "\n").first { $0.hasPrefix("## ") }
        XCTAssertEqual(newest?.split(separator: " ").dropFirst().first.map(String.init), Gosling.version)
        XCTAssertTrue(try text("README.md").contains("## What's new\n\n**\(Gosling.version)**"),
                      "the README's \"What's new\" starts with another version")
    }
}
