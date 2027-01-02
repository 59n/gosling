import SwiftUI
import Gosling

/// One screen, three jobs: find a strap, show its hello, run a real
/// historical sync. Everything here goes through the public Gosling API,
/// which is the point: if the harness is wrong, this screen shows it.
struct ContentView: View {
    @State private var browser = StrapBrowser()
    @State private var strap: Strap?
    @State private var straps: [StrapDevice] = []
    @State private var bluetooth: String?
    @State private var problem: String?
    @State private var hello: Hello?
    @State private var log: [String] = []
    @State private var dataPackets = 0
    @State private var heartRate: Double?
    @State private var syncing = false
    @State private var session: HistorySync?
    @State private var rawRecords = 0
    @State private var rawArmed = false

    var body: some View {
        NavigationStack {
            Group {
                if strap != nil {
                    sessionView
                } else {
                    scanView
                }
            }
            .navigationTitle("Hello Gosling")
        }
    }

    private var scanView: some View {
        List {
            if let bluetooth { Section { Text(bluetooth) } }
            Section("Found straps") {
                if straps.isEmpty {
                    Text("Scanning for 5.0 straps...")
                        .foregroundStyle(.secondary)
                }
                ForEach(straps, id: \.identifier) { device in
                    Button {
                        connect(device)
                    } label: {
                        HStack {
                            Text(device.name ?? "Strap")
                            Spacer()
                            if let rssi = device.rssi {
                                Text("\(rssi) dBm")
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
        }
        .onAppear { startScanning() }
    }

    private var sessionView: some View {
        List {
            if let bluetooth { Section { Text(bluetooth) } }
            if let problem { Section { Text(problem) } }
            if let hello {
                Section("Hello") {
                    LabeledContent("Serial", value: hello.serial)
                    LabeledContent("Firmware", value: hello.firmware)
                    LabeledContent("Battery", value: String(format: "%.1f%%", hello.batteryPercent))
                    LabeledContent("Lock", value: lockText(hello.lock))
                    if let onWrist = hello.onWrist {
                        LabeledContent("On wrist", value: onWrist ? "yes" : "no")
                    }
                }
            }
            Section("Session") {
                LabeledContent("Data packets", value: "\(dataPackets)")
                if let heartRate {
                    LabeledContent("Heart rate", value: String(format: "%.0f BPM", heartRate))
                }
                LabeledContent("Raw records (0x2B)", value: "\(rawRecords)")
                Button(syncing ? "Syncing..." : "Sync history") {
                    startSync()
                }
                .disabled(syncing)
                if session != nil && !session!.finished {
                    Button("Stop drain") { stopSync() }
                }
                Button("Buzz the strap") { strap?.buzz(loops: 3) }
                Button(rawArmed ? "Stop raw stream" : "Arm raw stream (0x2B)") {
                    if rawArmed {
                        strap?.stopRawStream()
                        rawArmed = false
                        add("raw stream: stopped")
                    } else {
                        rawArmed = strap?.armRawStream() != nil
                        add(rawArmed ? "raw stream: armed, watching for 0x2B records" : "raw stream: not connected")
                    }
                }
                Button("Disconnect") { disconnect() }
            }
            Section("Frames (latest first)") {
                ForEach(log.prefix(50), id: \.self) { line in
                    Text(line)
                        .font(.system(.caption, design: .monospaced))
                }
            }
        }
    }

    private func lockText(_ lock: Hello.LockState?) -> String {
        switch lock {
        case .locked: return "locked"
        case .unlocked: return "unlocked"
        case .notInitialised: return "not initialised"
        case .none: return "?"
        }
    }

    private func startScanning() {
        browser.onStrapFound = { device in
            // By identifier: the signal strength differs with every report.
            if !straps.contains(where: { $0.identifier == device.identifier }) { straps.append(device) }
        }
        // Fires for as long as this screen lives, also while connected.
        browser.onPowerChange = { state in
            switch state {
            case .poweredOn: bluetooth = nil
            case .poweredOff: bluetooth = "Bluetooth is off"
            case .unauthorized: bluetooth = "Bluetooth permission denied"
            default: bluetooth = "Bluetooth is not ready"
            }
        }
        browser.start()
    }

    private func connect(_ device: StrapDevice) {
        let s = Strap()
        strap = s
        problem = nil
        s.onHello = { h in
            hello = h
            problem = nil
            add("hello: \(h.serial), fw \(h.firmware), battery \(String(format: "%.1f%%", h.batteryPercent))")
        }
        s.onFrame = { frame in
            handle(frame)
        }
        // The link is up, but the strap does not answer on it.
        s.onLinkProblem = { found in
            switch found {
            case .pairingNeeded:
                problem = "The strap is not paired. Tap it firmly, over and over, until its lights "
                    + "flash blue. Then disconnect here and connect again while they flash."
            case .strapError(.silentStrap):
                problem = "The strap does not answer. Put it on your wrist and connect again after half a minute."
            case .linkNotRenewed:
                problem = "The old connection is still there. Close other apps that use the strap."
            default:
                problem = "The strap's own service does not work on this link."
                add("link problem: \(found)")
            }
        }
        s.onHeartRate = { bpm, _ in heartRate = Double(bpm) }
        s.onDisconnect = { error in
            problem = nil
            heartRate = nil
            rawArmed = false
            add("link dropped: \(error?.localizedDescription ?? "unknown")")
        }
        s.connect(to: device.identifier)
    }

    /// Ends the link and goes back to the scan list.
    private func disconnect() {
        strap?.disconnect()
        strap = nil
        session = nil
        syncing = false
        rawArmed = false
        hello = nil
        problem = nil
        heartRate = nil
        straps = []
        // A fresh scan: a running one does not report the same strap twice.
        browser.stop()
    }

    private func handle(_ frame: Frame) {
        if let packet = frame.dataPacket {
            // `packet` holds a stored record: save it here in a real app.
            _ = packet
            dataPackets += 1
            return
        }
        if let raw = frame.realtimeRawSample {
            rawRecords += 1
            if rawRecords == 1 {
                add("first raw record: rev \(raw.revision), \(raw.params.count) bytes")
            }
            return
        }
        if let event = frame.event {
            add("event: code 0x\(String(event.code, radix: 16)), seq \(event.seq)")
            return
        }
        add("frame: \(frame.kind)")
    }

    /// Stops the drain. The session sends no event for a stop you asked for
    /// yourself; what was not acknowledged stays on the strap.
    private func stopSync() {
        session?.abort()
        syncing = false
        add("history: stopped")
    }

    private func startSync() {
        guard let strap else { return }
        dataPackets = 0
        // The harness runs the whole offload conversation: abort leftover,
        // query range, trigger, ack every burst. The app just listens.
        let s = strap.syncHistory()
        session = s
        // After syncHistory(): a session it replaces still reports
        // .superseded in there, and that sets syncing to false.
        syncing = true
        s.onEvent = { event in
            switch event {
            case .burstStart:
                add("history: burst start")
            case .record:
                break // handled by onFrame, which still sees every packet
            case .unparsedRecord(let frame):
                add("history: a record Gosling does not decode, \(frame.raw.count) bytes")
            case .burstEnd:
                add("history: burst end, strap acked")
            case .complete(let records):
                add("history: complete, \(records) records")
                syncing = false
            case .damagedFrame(let bytes):
                add("history: a damaged frame, \(bytes.count) bytes")
            case .burstDamaged:
                add("history: burst arrived damaged, not acked; sync again to get it")
                syncing = false
            case .stalled:
                add("history: the strap went quiet; sync again later")
                syncing = false
            case .superseded:
                add("history: stopped, something else took the strap over (a newer sync, or the raw stream)")
                syncing = false
            default:
                // .linkDropped, and whatever a later version adds.
                add("history: \(event)")
                if session?.finished != false { syncing = false }
            }
        }
        add("sync started: session owns 0x14, 0x22, 0x16, 0x17 now")
    }

    private func add(_ line: String) {
        log.insert(line, at: 0)
    }
}