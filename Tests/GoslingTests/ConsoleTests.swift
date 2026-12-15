import XCTest
@testable import Gosling

final class ConsoleTests: XCTestCase {
    func testBatchedWritesChunksAtEight() {
        let lines = (1...20).map { "cmd \($0)" }
        let writes = Console.batchedWrites(from: lines)
        XCTAssertEqual(writes.count, 3, "20 lines at 8 per write = 8+8+4")
        // Each write is its lines joined by newline, trailing newline kept.
        XCTAssertEqual(String(data: writes[0], encoding: .utf8),
                       (1...8).map { "cmd \($0)" }.joined(separator: "\n") + "\n")
        XCTAssertEqual(String(data: writes[2], encoding: .utf8),
                       "cmd 17\ncmd 18\ncmd 19\ncmd 20\n")
    }

    func testBatchedWritesEmptyInput() {
        XCTAssertEqual(Console.batchedWrites(from: []), [])
    }

    func testTextLinesExtractsPrintableAscii() {
        // A console line followed by CRLF.
        let bytes = Array("Battery: 74.4%\r\n".utf8)
        XCTAssertEqual(Console.textLines(from: bytes), ["Battery: 74.4%"])
    }

    func testTextLinesMarksControlBytesInPlace() {
        // printable() maps non-printables to "." in place, same line.
        let bytes = Array("hello\u{00}world\n   \nsecond line\r\nmore".utf8)
        let lines = Console.textLines(from: bytes)
        XCTAssertEqual(lines, ["hello.world", "second line", "more"])
    }

    func testTextLinesNilForPureControlBytes() {
        XCTAssertNil(Console.textLines(from: [0x00, 0x0D, 0x0A]))
        XCTAssertNil(Console.textLines(from: []))
    }
}
