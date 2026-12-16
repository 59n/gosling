import XCTest
@testable import Gosling

/// The public-surface allow-list: the harness's promise that nothing
/// destructive or memory-writing is reachable from an app. The raw
/// ``Strap/send(command:params:seq:)`` write is internal, so the only
/// commands an app can send are the curated ones below. This test scans
/// the transport sources and fails the moment a new `public func`
/// appears on `Strap` that is not on the list, forcing a deliberate
/// decision instead of a silent widening.
final class PublicSurfaceTests: XCTestCase {

    /// Every `public func` in the Strap transport files, by name.
    /// The CoreBluetooth delegate methods are here because the delegate
    /// conformance itself is public; they carry no strap commands.
    private let allowedNames: Set<String> = [
        // Lifecycle
        "connect", "disconnect",
        // Curated commands (the harmless-by-construction surface)
        "armRealtimeHR", "armRawStream", "armWrites", "stopRawStream",
        "toggleLiveSteps", "syncHistory", "setClock",
        // Curated ECG commands (Strap+Ecg.swift), plus the pure plans
        "selectEcgWrist", "setEcgFiltered", "setEcgRawSave",
        "controlEcg", "abortHistoricalTransmits",
        "ecgStartPlan", "ecgRestartPlan", "ecgStopPlan",
        // CoreBluetooth delegate callbacks
        "centralManagerDidUpdateState", "centralManager", "peripheral",
    ]

    private func packageRoot() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // Tests/GoslingTests
            .deletingLastPathComponent()   // Tests
            .deletingLastPathComponent()   // package root
    }

    private func publicFuncNames(in fileName: String) throws -> Set<String> {
        let url = packageRoot()
            .appendingPathComponent("Sources/Gosling/Transport")
            .appendingPathComponent(fileName)
        let source = try String(contentsOf: url, encoding: .utf8)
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
        for file in ["Strap.swift", "Strap+Commands.swift", "Strap+Ecg.swift", "Strap+CoreBluetooth.swift"] {
            found.formUnion(try publicFuncNames(in: file))
        }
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
        let commands = packageRoot()
            .appendingPathComponent("Sources/Gosling/Transport")
            .appendingPathComponent("Strap+Commands.swift")
        let source = try String(contentsOf: commands, encoding: .utf8)
        XCTAssertFalse(source.contains("public func sendConsole"),
                       "the console channel is harness plumbing; it stays internal")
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