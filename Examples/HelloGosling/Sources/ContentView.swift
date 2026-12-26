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
                    Button("Stop drain") { session?.abort() }
                }
                Button("Buzz the strap") { strap?.buzz(loops: 3) }
                Button(rawArmed ? "Stop raw stream" : "Arm raw stream (0x2B)") {
                    if rawArmed {
                        strap?.stopRawStream()
                        rawArmed = false
                        add("raw stream: stopped")
                    } else {
                        strap?.armRawStream()
                        rawArmed = true
                        add("raw stream: armed, watching for 0x2B records")
                    }
                }
                Button("Disconnect") { strap?.disconnect() }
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
            if !straps.contains(device) { straps.append(device) }
        }
        browser.onPowerChange = { state in
            switch state {
            case .poweredOn: bluetooth = nil
            case .poweredOff: bluetooth = "Bluetooth is off"
            case .unauthorized: bluetooth = "Bluetooth permission denied"
            default: bluetooth = "Bluetooth: \(state)"
            }
        }
        browser.start()
    }

    private func connect(_ device: StrapDevice) {
        let s = Strap()
        strap = s
        s.onHello = { h in
            hello = h
            add("hello: \(h.serial), fw \(h.firmware), battery \(String(format: "%.1f%%", h.batteryPercent))")
        }
        s.onFrame = { frame in
            handle(frame)
        }
        s.onDisconnect = { error in
            add("link dropped: \(error?.localizedDescription ?? "unknown")")
        }
        s.connect(to: device.identifier)
    }

    private func handle(_ frame: Frame) {
        if let packet = frame.dataPacket {
            dataPackets += 1
            if let hr = packet.heartRate { heartRate = Double(hr) }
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

    private func startSync() {
        syncing = true
        dataPackets = 0
        heartRate = nil
        // The harness runs the whole offload conversation: abort leftover,
        // query range, trigger, ack every burst. The app just listens.
        let s = strap!.syncHistory()
        session = s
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
            case .linkDropped:
                add("history: link dropped mid-drain")
                syncing = false
            case .damagedFrame(let bytes):
                add("history: a damaged frame, \(bytes.count) bytes")
            case .burstDamaged:
                add("history: burst arrived damaged, not acked; sync again to get it")
                syncing = false
            case .superseded:
                add("history: replaced by a newer sync")
            }
        }
        add("sync started: session owns 0x14, 0x22, 0x16, 0x17 now")
    }

    private func add(_ line: String) {
        log.insert(line, at: 0)
    }
}