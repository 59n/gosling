// ReferenceIntegration/StrapAdapter.swift
//
// THE reference shape for folding Gosling into an app: one adapter object
// that owns the Strap and the StrapBrowser and turns their callbacks into
// published app state. Copy this file, rename the state fields you don't
// need, delete the ones you do. It has no SwiftUI and no app dependencies,
// so it also compiles as documentation.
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
    /// What the user has to do about the link, nil when nothing: the strap is
    /// connected but does not answer (see ``Strap/LinkProblem``).
    var linkProblem: Strap.LinkProblem?
    /// Whether a history sync is running.
    var syncing = false
    /// How the last history sync went wrong, nil when it did not. Its records
    /// are still on the strap: sync again.
    var syncProblem: String?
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
/// @StateObject private var adapter = StrapAdapter()
/// // at launch: adapter.saveRecord and adapter.saveUndecoded = your store
/// // scanView:  adapter.startScanning(); list adapter.foundStraps
/// // connect:   adapter.connect(to: device)
/// // screen:    reads adapter.state.phase / .linkProblem / .hello / .heartRate
/// ```
@MainActor final class StrapAdapter: ObservableObject {
    /// The published state. Assign `onStateChange` (or observe the
    /// publisher) to re-render on every change.
    @Published private(set) var state = StrapLiveState()

    /// Straps the scan has found, newest last. The view lists this. The
    /// connected strap stays in it, because a running scan does not report the
    /// same strap twice: taken out, it would not come back after a disconnect.
    @Published private(set) var foundStraps: [StrapDevice] = []

    /// Every state change, for apps that prefer a callback to Combine.
    var onStateChange: ((StrapLiveState) -> Void)?

    /// Stores one history record, durably, before it returns true. The strap
    /// deletes a burst of records once it is acknowledged, and the adapter
    /// acknowledges only when every save of the burst said true.
    var saveRecord: ((DataPacket) -> Bool)?

    /// Stores the bytes of a record Gosling could not decode, or of a damaged
    /// frame, under the same rule. Keep them: a later version may read them.
    var saveUndecoded: (([UInt8]) -> Bool)?

    private var browser: StrapBrowser?
    private var strap: Strap?

    // MARK: Scanning

    /// Starts the scan, also again after ``stopScanning()``. Safe to call
    /// repeatedly.
    func startScanning() {
        if let browser {
            browser.start()
            return
        }
        let b = StrapBrowser()
        b.onStrapFound = { [weak self] device in
            MainActor.assumeIsolated {
                guard let self else { return }
                // By identifier: the signal strength differs with every report.
                if !self.foundStraps.contains(where: { $0.identifier == device.identifier }) {
                    self.foundStraps.append(device)
                }
            }
        }
        b.onPowerChange = { [weak self] power in
            MainActor.assumeIsolated {
                guard let self else { return }
                if power != .poweredOn {
                    self.appendLog("Bluetooth state: \(power.rawValue)")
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
    /// turns it into ``StrapLiveState/hello``. Gosling also sets the strap's
    /// clock (the default `autoClockOnHello`): without it a strap stores nothing.
    func connect(to device: StrapDevice) {
        // One strap at a time: an old connection must not keep reporting here.
        disconnect()
        let s = Strap()
        strap = s

        s.onPhase = { [weak self] phase in self?.publish { $0.phase = phase } }
        s.onBondChange = { [weak self] bond in
            self?.publish { $0.log.insert("bond: \(bond)", at: 0) }
        }
        s.onHello = { [weak self] hello in
            self?.publish { $0.hello = hello
                            $0.linkProblem = nil }
            self?.appendLog("hello: fw \(hello.firmware), battery \(hello.batteryPercent)")
        }
        s.onHeartRate = { [weak self] bpm, _ in
            self?.publish { $0.heartRate = bpm }
        }
        // Connected, but the strap does not answer. For .pairingNeeded, tell
        // the user: tap the strap firmly, over and over, until its lights
        // flash blue, then connect again while they flash.
        s.onLinkProblem = { [weak self] problem in
            self?.publish { $0.linkProblem = problem }
        }
        s.onDisconnect = { [weak self] error in
            self?.publish { $0.linkProblem = nil
                            $0.heartRate = nil }
            self?.appendLog("link dropped: \(error?.localizedDescription ?? "unknown")")
        }
        s.onFrame = { [weak self] frame in self?.ingest(frame) }
        s.onLog = { [weak self] line in self?.appendLog(line) }

        publish { $0.strapName = device.name }
        s.connect(to: device.identifier)
    }

    /// Disconnects and forgets the strap. The scan keeps running.
    func disconnect() {
        // Your own disconnect is no sync problem: end a running sync first,
        // without an event. What was not acknowledged stays on the strap.
        strap?.historySession?.abort()
        strap?.disconnect()
        strap = nil
        publish { $0.phase = .disconnected
                   $0.hello = nil
                   $0.linkProblem = nil
                   $0.syncing = false
                   $0.syncProblem = nil
                   $0.heartRate = nil }
    }

    // MARK: Strap commands the adapter already knows you want

    /// Switches the live heart rate on or off. It is on from the start and
    /// needs no command: ``Strap/onHeartRate`` delivers it.
    func setLiveHeartRate(_ on: Bool) {
        strap?.wantsHeartRate = on
        if !on { publish { $0.heartRate = nil } }
    }

    /// Runs ONE historical-offload session. Pass `stopAfterRecords` to
    /// backfill a slice instead of the whole ~20-day buffer.
    ///
    /// Set ``saveRecord`` and ``saveUndecoded`` first: with nowhere to store
    /// the records this does nothing, because an acknowledged record is gone
    /// from the strap.
    @discardableResult
    func syncHistory(stopAfterRecords: Int? = nil) -> HistorySync? {
        guard let s = strap else { return nil }
        guard let saveRecord, let saveUndecoded else {
            appendLog("history: set saveRecord and saveUndecoded first")
            return nil
        }
        let session = s.syncHistory()
        // The adapter acknowledges each burst itself, after the saves.
        session.holdAcks = true
        session.stopAfterRecords = stopAfterRecords
        publish { $0.syncing = true
                   $0.syncProblem = nil }
        // Never set back to true: the first burst end after a failed save stops
        // the sync. Damaged bytes can also arrive between two bursts, and then
        // count for the next one.
        var allSaved = true
        session.onEvent = { [weak self, weak session] event in
            switch event {
            case .burstStart:
                break
            case .record(let packet):
                if !saveRecord(packet) { allSaved = false }
            case .unparsedRecord(let frame):
                if !saveUndecoded(frame.raw) { allSaved = false }
            case .damagedFrame(let bytes):
                if !saveUndecoded(bytes) { allSaved = false }
            case .burstEnd:
                if allSaved {
                    session?.acknowledgeBurst()
                } else {
                    // Not acknowledged, so the strap keeps this burst.
                    session?.abort()
                    self?.syncEnded(problem: "a record could not be saved")
                }
            case .complete(let n):
                self?.appendLog("history: complete, \(n) records")
                self?.syncEnded(problem: allSaved ? nil : "a record could not be saved")
            default:
                // .burstDamaged, .linkDropped, .stalled, .superseded, and
                // whatever a later version adds: when it ended the session, the
                // sync did not finish. A newer syncHistory() reports
                // .superseded here before it returns, and the state is then set
                // for the new session.
                if session?.finished != false { self?.syncEnded(problem: "\(event)") }
            }
        }
        return session
    }

    /// Stops a running sync. The strap keeps what was not acknowledged. The
    /// session sends no event for a stop you asked for yourself.
    func stopSync() {
        strap?.historySession?.abort()
        publish { $0.syncing = false }
    }

    /// Buzzes the strap.
    func buzz(loops: Int = 1) { strap?.buzz(loops: loops) }

    // MARK: Private

    private func ingest(_ frame: Frame) {
        // History records also pass here; syncHistory() already stores them.
        if frame.realtimeRawSample != nil {
            appendLog("raw 0x2B record arrived")
        }
    }

    private func syncEnded(problem: String?) {
        if let problem { appendLog("history: \(problem), sync again to get the rest") }
        publish { $0.syncing = false
                   $0.syncProblem = problem }
    }

    private func appendLog(_ line: String) {
        publish { $0.log.insert(line, at: 0) }
    }

    private func publish(_ mutate: (inout StrapLiveState) -> Void) {
        mutate(&state)
        onStateChange?(state)
    }
}