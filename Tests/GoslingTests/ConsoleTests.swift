import XCTest
@testable import Gosling

final class ConsoleTests: XCTestCase {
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
