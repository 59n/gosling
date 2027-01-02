import XCTest
@testable import Gosling

/// The public-surface allow-list: the harness's promise that nothing
/// destructive or memory-writing is reachable from an app. The raw
/// ``Strap/send(command:params:seq:)`` write is internal, so the only
/// commands an app can send are the curated ones below. This test scans
/// EVERY Swift file under Sources/Gosling and fails the moment a new
/// `public func` appears inside a ``Strap`` declaration (the class itself
/// or an `extension Strap` block) that is not on the list, forcing a
/// deliberate decision instead of a silent widening.
final class PublicSurfaceTests: XCTestCase {

    /// Every `public func` on `Strap` anywhere in the package, by name.
    /// The CoreBluetooth delegate methods are here because the delegate
    /// conformance itself is public; they carry no strap commands.
    private let allowedNames: Set<String> = [
        // Lifecycle
        "connect", "disconnect", "renewLink",
        // Curated commands (the harmless-by-construction surface)
        "armRealtimeHR", "disarmRealtimeHR", "armRawStream", "armWrites", "stopRawStream",
        "toggleLiveSteps", "syncHistory", "setClock",
        // Curated ECG commands (Strap+Ecg.swift), plus the pure plans
        "selectEcgWrist", "setEcgFiltered", "setEcgRawSave",
        "controlEcg", "abortHistoricalTransmits",
        "ecgStartPlan", "ecgRestartPlan", "ecgStopPlan",
        // Haptics (Protocol/Haptics.swift): fire and silence the motor
        "buzz", "stopBuzz",
        // Firmware alarm (Protocol/Alarm.swift): arm, read, run, disarm
        "armAlarm", "readArmedAlarm", "runAlarm", "disarmAlarm",
        // CoreBluetooth delegate callbacks
        "centralManagerDidUpdateState", "centralManager", "peripheral",
    ]

    /// How many files must contribute at least one `Strap` declaration span
    /// (Strap.swift, Strap+Commands.swift, Strap+Ecg.swift,
    /// Strap+CoreBluetooth.swift, Haptics.swift, Alarm.swift): a scan that
    /// finds nothing is a broken scan, not a clean one.
    private let minimumFilesWithStrapSpans = 6

    private func packageRoot() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // Tests/GoslingTests
            .deletingLastPathComponent()   // Tests
            .deletingLastPathComponent()   // package root
    }

    /// Whether a line opens a `Strap` declaration span: an `extension Strap`
    /// block (the line starts with `extension Strap` followed by a space,
    /// `{` or `:`; `extension StrapBrowser` does NOT count) or a
    /// `class Strap` declaration.
    private func opensStrapSpan(_ line: String) -> Bool {
        if line.hasPrefix("extension Strap") {
            let next = line.dropFirst("extension Strap".count).first
            return next == " " || next == "{" || next == ":"
        }
        if let range = line.range(of: "class Strap") {
            let next = line[range.upperBound...].first
            return next == " " || next == "{" || next == ":"
        }
        return false
    }

    /// The text of every `Strap` declaration span in one file: from the
    /// opening line to the next line that is exactly `}` (the declaration's
    /// own closing brace, at column zero; nested braces are indented).
    private func strapSpanTexts(in source: String) -> [String] {
        var spans: [String] = []
        var openLine: String?
        for line in source.components(separatedBy: "\n") {
            if let current = openLine {
                if line == "}" {
                    spans.append(current)
                    openLine = nil
                } else {
                    openLine = current + "\n" + line
                }
            } else if opensStrapSpan(line) {
                openLine = line
            }
        }
        return spans
    }

    /// Every `public func` name in one chunk of source text.
    private func publicFuncNames(in source: String) throws -> Set<String> {
        let pattern = #"public (?:nonisolated )?(?:static )?func (?<name>\w+)"#
        var names = Set<String>()
        for match in source.matches(of: try Regex(pattern)) {
            if let name = match.output["name"]?.substring {
                names.insert(String(name))
            }
        }
        return names
    }

    func testPublicStrapFuncsAreExactlyTheAllowList() throws {
        var found = Set<String>()
        var filesWithStrapSpans = Set<String>()
        let sources = packageRoot().appendingPathComponent("Sources/Gosling")
        guard let enumerator = FileManager.default.enumerator(at: sources,
                                                              includingPropertiesForKeys: nil) else {
            return XCTFail("cannot enumerate \(sources.path)")
        }
        for case let url as URL in enumerator where url.pathExtension == "swift" {
            let source = try String(contentsOf: url, encoding: .utf8)
            let spans = strapSpanTexts(in: source)
            guard !spans.isEmpty else { continue }
            filesWithStrapSpans.insert(url.lastPathComponent)
            for span in spans {
                found.formUnion(try publicFuncNames(in: span))
            }
        }
        XCTAssertGreaterThanOrEqual(filesWithStrapSpans.count, minimumFilesWithStrapSpans,
                                    "the scan found Strap declarations in too few files: "
                                    + "\(filesWithStrapSpans.sorted()); a broken scan must not pass")
        XCTAssertEqual(found, allowedNames,
                       "a public func appeared that is not on the allow-list: "
                       + "decide whether an app should reach it, then update "
                       + "this test and the Strap.send doc comment")
    }

    func testRawWriteStaysInternal() throws {
        for file in ["Strap.swift", "Strap+Commands.swift"] {
            let url = packageRoot()
                .appendingPathComponent("Sources/Gosling/Transport")
                .appendingPathComponent(file)
            let source = try String(contentsOf: url, encoding: .utf8)
            XCTAssertFalse(source.contains("public func send(command"),
                           "\(file): the raw command write must stay internal")
        }
    }

    /// Every callback an app can set on `Strap`, by name.
    func testPublicCallbacksAreExactlyTheAllowList() throws {
        let url = packageRoot().appendingPathComponent("Sources/Gosling/Transport/Strap.swift")
        let source = try String(contentsOf: url, encoding: .utf8)
        var found = Set<String>()
        for match in source.matches(of: try Regex(#"public var (?<name>on[A-Z]\w+):"#)) {
            if let name = match.output["name"]?.substring { found.insert(String(name)) }
        }
        XCTAssertEqual(found, ["onHello", "onFrame", "onDisconnect", "onWriteRefusal", "onHeartRate",
                               "onDeviceInfo", "onBatteryLevel", "onConsoleLine", "onLog", "onPhase",
                               "onBondChange", "onLinkProblem", "onPowerChange"],
                       "a public callback changed: decide whether an app needs it, then update this test")
    }

    /// The public initialisers, deliberately: the restore identifier is
    /// opt-in and defaults to nil, so `Strap()` keeps working unchanged.
    func testPublicInitIsExactlyTheAllowList() throws {
        let url = packageRoot()
            .appendingPathComponent("Sources/Gosling/Transport")
            .appendingPathComponent("Strap.swift")
        let source = try String(contentsOf: url, encoding: .utf8)
        let pattern = #"public init\((?<sig>[^)]*)\)"#
        var found = Set<String>()
        for match in source.matches(of: try Regex(pattern)) {
            if let sig = match.output["sig"]?.substring {
                found.insert(String(sig))
            }
        }
        XCTAssertEqual(found, ["restoreIdentifier: String? = nil"],
                       "a public init appeared that is not on the allow-list: "
                       + "decide whether an app should reach it, then update this test")
    }
}