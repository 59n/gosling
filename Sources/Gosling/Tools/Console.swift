import Foundation

/// The debug console: text in, text out. INTERNAL, not public API.
///
/// App builders never touch the console. It is ASCII text on the console's
/// output characteristic (fd4b0009) in answer to text lines written to its
/// input characteristic (fd4b0008); the harness's own tests and tools use it.
///
/// The console is *text*, not frames: no SOF, no CRCs, no routing. A
/// command is a line of ASCII ending in newline; the answer is more lines.
/// That is why ``Strap`` routes fd4b0009 notifications through
/// ``Console/textLines(from:)`` instead of into the frame parser.
enum Console {
    /// Joins command lines into write payloads, at most
    /// ``LinkEtiquette/maxBatchPerWrite`` (8) lines per write.
    ///
    /// Measured: the strap answers every line of a batch, so batching
    /// means fewer writes, and one long-lived connection survives 15+
    /// writes without the strap dropping it.
    ///
    /// Each line keeps its trailing newline: the strap's console reads
    /// commands line by line, and a batch is just several lines in one
    /// write. Pure formatting, so it is testable without a strap.
    static func batchedWrites(from lines: [String]) -> [Data] {
        guard !lines.isEmpty else { return [] }
        var writes: [Data] = []
        var batch: [String] = []
        for line in lines {
            batch.append(line)
            if batch.count == LinkEtiquette.maxBatchPerWrite {
                writes.append(payload(from: batch))
                batch = []
            }
        }
        if !batch.isEmpty { writes.append(payload(from: batch)) }
        return writes
    }

    private static func payload(from lines: [String]) -> Data {
        Data((lines.joined(separator: "\n") + "\n").utf8)
    }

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
