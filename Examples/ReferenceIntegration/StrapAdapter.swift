// ReferenceIntegration/StrapAdapter.swift
//
// THE reference shape for folding Gosling into an app: one adapter object
// that owns the Strap and the StrapBrowser and turns their callbacks into
// published app state. Copy this file, rename the state fields you don't
// need, delete the ones you do. It has no SwiftUI and no app dependencies,
// so it also compiles as documentation.
//
// The worked version in the wild: the author's own app, whose
// GoslingStrapSource folds a Strap into the app's shared LiveState the
// same way (hello -> identity, data packets -> persisted samples, frames
// -> a tally + first-of-kind log line).
//
// Why an adapter object and not callbacks in the view:
//
//   • The view model stays dumb: it reads `state` and renders. All the
//     "when X arrives, update Y" logic lives in ONE place.
//   • The adapter outlives screens: strap state survives navigation.
//   • Swapping the backend (e.g. a second client, or the Simulator for
//     previews/tests) touches the adapter only.

import Foundation
import Combine
import Gosling

/// The app-facing state the adapter publishes. Every field starts at a
/// renderable value, so a screen can show this from the first frame.
struct StrapLiveState {
    /// What the connection is doing right now (see ``Strap/ConnectionPhase``).
    var phase: Strap.ConnectionPhase = .disconnected
    /// The strap's identity, once the hello lands.
    var hello: Hello?
    /// Live heart rate in BPM, from the standard 0x2A37 profile.
    var heartRate: Int?
    /// The strap's name as advertised, when known.
    var strapName: String?
    /// The harness's diagnostics, newest first. Dogfood apps show this;
    /// shipping apps can ignore it.
    var log: [String] = []
}

/// Owns the scan and the connection, folds every callback into
/// ``StrapLiveState``, and republishes on change.
///
/// Usage:
///
/// ```swift
/// @State private var adapter = StrapAdapter()
/// // scanView:  adapter.startScanning(); list adapter.onStrapsFound
/// // connect:   adapter.connect(to: device)
/// // screen:    reads adapter.state.phase / .hello / .heartRate
/// ```
@MainActor final class StrapAdapter: ObservableObject {
    /// The published state. Assign `onStateChange` (or observe the
    /// publisher) to re-render on every change.
    @Published private(set) var state = StrapLiveState()

    /// Straps the scan has found, newest last. The view lists this.
    @Published private(set) var foundStraps: [StrapDevice] = []

    /// Every state change, for apps that prefer a callback to Combine.
    var onStateChange: ((StrapLiveState) -> Void)?

    private var browser: StrapBrowser?
    private var strap: Strap?

    // MARK: Scanning

    /// Starts the scan. Safe to call repeatedly; scans once.
    func startScanning() {
        guard browser == nil else { return }
        let b = StrapBrowser()
        b.onStrapFound = { [weak self] device in
            MainActor.assumeIsolated {
                guard let self else { return }
                if !self.foundStraps.contains(device) {
                    self.foundStraps.append(device)
                }
            }
        }
        b.onPowerChange = { [weak self] power in
            MainActor.assumeIsolated {
                guard let self else { return }
                if power != .poweredOn {
                    self.publish { $0.strapName = nil
                                   $0.log.insert("Bluetooth: \(power)", at: 0) }
                }
            }
        }
        browser = b
        b.start()
    }

    /// Stops the scan (the strap keeps its connection).
    func stopScanning() {
        browser?.stop()
    }

    // MARK: Connecting

    /// Connects to a scanned strap. The hello fires itself; the adapter
    /// turns it into ``StrapLiveState/hello`` and clocks the strap (the
    /// default `autoClockOnHello`), so an un-clocked strap banks nothing.
    func connect(to device: StrapDevice) {
        let s = Strap()
        strap = s

        s.onPhase = { [weak self] phase in self?.publish { $0.phase = phase } }
        s.onBondChange = { [weak self] bond in
            self?.publish { $0.log.insert("bond: \(bond)", at: 0) }
        }
        s.onHello = { [weak self] hello in
            self?.publish { $0.hello = hello }
            self?.appendLog("hello: fw \(hello.firmware), battery \(hello.batteryPercent)")
        }
        s.onHeartRate = { [weak self] bpm, _ in
            self?.publish { $0.heartRate = bpm }
        }
        s.onDisconnect = { [weak self] error in
            self?.appendLog("link dropped: \(error?.localizedDescription ?? "unknown")")
        }
        s.onFrame = { [weak self] frame in self?.ingest(frame) }
        s.onLog = { [weak self] line in self?.appendLog(line) }

        foundStraps.removeAll { $0.identifier == device.identifier }
        publish { $0.strapName = device.name }
        s.connect(to: device.identifier)
    }

    /// Disconnects and forgets the strap. The scan keeps running.
    func disconnect() {
        strap?.disconnect()
        strap = nil
        publish { $0.phase = .disconnected
                   $0.hello = nil
                   $0.heartRate = nil }
    }

    // MARK: Strap commands the adapter already knows you want

    /// Starts live heart rate. Call after the hello (or any time).
    func armLiveHeartRate() { strap?.armRealtimeHR() }

    /// Runs ONE historical-offload session. Pass `stopAfterRecords` to
    /// backfill a slice instead of the whole ~20-day buffer.
    @discardableResult
    func syncHistory(stopAfterRecords: Int? = nil) -> HistorySync? {
        guard let s = strap else { return nil }
        let session = s.syncHistory()
        session.onEvent = { [weak self] event in
            if case .complete(let n) = event {
                self?.appendLog("history: complete, \(n) records")
            }
        }
        session.stopAfterRecords = stopAfterRecords
        return session
    }

    /// Buzzes the strap.
    func buzz(loops: Int = 1) { strap?.buzz(loops: loops) }

    // MARK: Private

    private func ingest(_ frame: Frame) {
        // Data packets are the historical drain's payload; the app decides
        // what to persist (the schema stays the app's). The reference sink:
        // append (date, heartRate) from DataPacket's common head; the
        // per-shape fields live on HistoricalRecord and RealtimeRecord.
        if let packet = frame.dataPacket {
            // publish { ... } your store's insert here.
            _ = packet.date
            return
        }
        if frame.realtimeRawSample != nil {
            appendLog("raw 0x2B record arrived")
        }
    }

    private func appendLog(_ line: String) {
        publish { $0.log.insert(line, at: 0) }
    }

    private func publish(_ mutate: (inout StrapLiveState) -> Void) {
        mutate(&state)
        onStateChange?(state)
    }
}