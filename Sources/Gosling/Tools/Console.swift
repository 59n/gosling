import Foundation

/// The debug console: text out. INTERNAL, not public API.
///
/// The strap's console output is ASCII text on its own characteristic
/// (fd4b0009); an app can listen to it on ``Strap/onConsoleLine``. Gosling
/// writes nothing to the console.
///
/// It is *text*, not frames: no SOF, no CRCs, no routing.
/// That is why ``Strap`` routes fd4b0009 notifications through
/// ``Console/textLines(from:)`` instead of into the frame parser.
enum Console {
    /// Extracts the text lines from a console notification's bytes.
    ///
    /// Mirrors the session tools' `printable()`: keep printable ASCII, end
    /// a line at CR or LF, mark any other byte as "." in place (the tools
    /// print console text best-effort, and the harness reads it the same
    /// way). Returns nil when the notification carried no text.
    static func textLines(from bytes: [UInt8]) -> [String]? {
        var out: [String] = []
        var current: [UInt8] = []
        for byte in bytes {
            if byte == 0x0D || byte == 0x0A {
                if !current.isEmpty { out.append(String(bytes: current, encoding: .utf8) ?? "") }
                current = []
            } else if byte >= 0x20 && byte < 0x7F {
                current.append(byte)
            } else {
                current.append(0x2E) // "." : non-printable, marked in place
            }
        }
        if !current.isEmpty { out.append(String(bytes: current, encoding: .utf8) ?? "") }
        // The session tools print a notification only when it survives
        // strip(".\n"): lines made purely of whitespace and non-printable
        // markers carry no console voice, so they drop out here too.
        let meaningful = out.filter { line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            return !trimmed.isEmpty && !trimmed.allSatisfy { $0 == "." }
        }
        return meaningful.isEmpty ? nil : meaningful
    }
}
