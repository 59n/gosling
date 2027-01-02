![Gosling](docs/images/banner.png)

# Gosling

A Swift package for WHOOP 5.0 and MG straps. It connects over Bluetooth, reads the strap's history and live
streams, and lets you build and test all of it without owning a strap.

Every decoded field says in its doc comment what backs it up: bytes from a real capture, statistics across
captures, or agreement with another open client. Link timings were measured on a real strap. Anything not
pinned down yet is listed in [UNKNOWNS.md](UNKNOWNS.md).

**Documentation: [59n.github.io/gosling](https://59n.github.io/gosling/documentation/gosling/).** Every type has
its own page, and [The wire protocol](https://59n.github.io/gosling/documentation/gosling/protocol) covers the
strap's side in one place: services, frame format, every command and packet, history sync and link behaviour.

Building an app on it, or changing the package? Read [AGENTS.md](AGENTS.md) first. Coming from another
client? [MIGRATION.md](MIGRATION.md) maps what you know onto Gosling.

![How Gosling fits between the strap and your app](docs/images/how-it-fits.png)

## What's new

**0.4.2**
- `Strap.renewLink()` replaces a link that is up but no longer delivers something, such as live heart rate.
- Straps on firmware 50.41, which refuse the newer hello, now connect instead of being reported as silent.

**0.4.1**
- Download progress: `HistorySync.progress` says how far a history download is and how much is still to come.
- Reading without removing: `HistorySync.keepsRecords` leaves the history on the strap for another app. New, and off
  unless you turn it on.

Coming from 0.3.8? A `switch` over every `HistorySync.Event` needs the new `.stalled` case; the rest is in
[MIGRATION.md](MIGRATION.md#from-gosling-038-or-earlier). Every version is in [CHANGELOG.md](CHANGELOG.md).

## What's in it

Version 0.4.2. Everything below exists and has tests.

- **`Strap` and `StrapBrowser`** handle Bluetooth: scan, connect, and the hello handshake runs by itself.
  The strap's identity arrives in one `Hello`. `Strap.phase` (connecting, connected, reconnecting,
  failed) gives your UI something to show, and `onPhase` reports every change.
- **Background use.** Create the strap with `Strap(restoreIdentifier:)` and iOS hands it back when it
  relaunches your app in the background, so an overnight link survives the app being closed. See the
  Background use article.
- **`HistorySync`** runs the whole history download for you, acks included. `abort()` is safe: anything
  not acked stays on the strap. If a burst arrives damaged the session ends without acking it
  (`.burstDamaged`): sync again to get it. If the strap goes quiet halfway, the session reports `.stalled`.
  `stopAfterRecords` splits a backlog of up to about 20 days into smaller syncs that pick up where the last one
  stopped. It stops at the end of the burst that reaches the number, so you can get slightly more than you asked for.
  Gosling doesn't schedule syncs: it pulls history when you call `strap.syncHistory()`. Call it when your app
  opens and on a timer while connected. The strap records every second, so each call has something new.
  `progress` says how far a download is. `keepsRecords` leaves the history on the strap for another app; it
  has been tried on one MG, not yet on a 5.0.
- **Live heart rate.** `Strap.onHeartRate` gives BPM and R-R intervals about once a second, with nothing to turn on.
  `armRealtimeHR()` adds a second stream, read by `RealtimeSample`. `Strap.armRawStream()` turns on the
  raw sensor stream. Our straps send motion there (revision 21); `RealtimeRawSample` hands those records over
  raw in `params`, with their layout in the protocol page. Of its five setup writes no
  run streamed without 106 (the IMU selector), but alone it starts nothing: 81 has to go first.
  An app that shows the number only while it is open can set `strap.wantsHeartRate = false` in between, so the
  strap stops sending it about once a second; the stored history keeps the beats.
- **Live steps.** `Strap.toggleLiveSteps(on:)` turns on the step stream on firmware 50.44, and
  `LiveStepsSample` reads its once-a-second packets. Reportedly it switches itself off after about 12 hours, so switch it on again every few hours.
- **Strap model and ECG (MG only).** `strap.deviceInfo` reads the model from the standard Device
  Information Service; `Hello.model` reads it from the serial prefix as the fallback.
  The curated ECG commands and the `ecgStartPlan` / `ecgRestartPlan` / `ecgStopPlan` write lists
  run an ECG reading. See [ECG (MG only)](#ecg-mg-only).
- **Battery level.** `strap.batteryLevel` reads the standard Bluetooth Battery service (0x180F), one
  byte 0 to 100 percent, and `onBatteryLevel` fires on every read and notification, so the figure stays
  live during the link. The hello's `batteryPercent` is only the one-shot at connect. `disarmRealtimeHR()`
  turns the live heart-rate stream off again to save strap battery.
- **`Haptics` and `Alarm`** buzz the strap and arm, run or cancel its alarm. `AlarmBuzz` picks the effects,
  repeats and a crescendo.
- **`LinkEtiquette`** holds the link's measured limits as constants: the 30-second reconnect cooldown,
  MTU 247 and the strap's three sleep states.
- **`EventPacket`** reads the strap's own pushes: errors, battery level, charging, the battery pack, double
  taps, on and off the wrist, and the 10-minute data tick, among others. The codes are documented in `Event.swift`.
- **`DataPacket`** is one stored record in one of four shapes: `HistoricalRecord`, the 124-byte record with
  heart rate, RR intervals, motion, temperatures and sleep state, `RealtimeRecord`, the rarer 88-byte
  24 Hz optical burst, `PublishedRecord` (filtered ECG and revision 22) and `RawEcgRecord`.
  `rawFrame` holds the whole record as the strap sent it, unknown bytes included: store that too.
- **`Frame` and `FrameAccumulator`** do the wire format: both checksums, routing and the 4-byte alignment
  the strap insists on. The accumulator puts split notifications back together (a raw ECG frame is 1,584
  bytes, far past the 247-byte MTU).
- **`Fixture` and `Simulator`** replay recorded sessions the way a live strap would, including the
  30-second pause after a reboot, with no Bluetooth involved. Fixtures cover a hello, a link drop and
  reconnect, a locked strap's hello, live steps, newer record types, and synthetic overnight and ECG data.
- **`StrapError`** names what goes wrong: a dead link, a silent strap, a write that never landed, the
  strap's short console window, an alignment rejection.
- **Examples.** `HelloGosling` is a small iOS app that scans, connects, shows the hello, syncs history and
  buzzes the strap. `ReferenceIntegration` is a single-file adapter worth copying: one object owns the
  strap and folds every callback into one published state.

![A debug session with the strap: its IMU menu, and a haptic sequence firing](docs/images/console-session.png)

## Compatibility

- **Tested on three straps and three firmware versions**: a WHOOP 5.0 and two MGs, on 50.41.1.0 (one MG), 50.43.2 and 50.44.1.0.
  All use the same wire format. Live steps need firmware 50.44 or newer; nothing else is known to depend on
  the version, except the hello: 50.41 refuses the newer form, so Gosling falls back to the older one. It was
  reported on a 5.0 and tested on an MG, both on 50.41.1.0.
- **Whether a strap is locked depends on its firmware, not on Gosling.** A strap on firmware without the lock
  works out of the box. A locked strap answers the hello and then refuses history and live streams. Gosling
  doesn't unlock straps or change firmware. The lock state is in `Hello.lock`, so your app can tell the wearer.
- **The strap has to be paired.** Its own service refuses an unpaired link. Tap the strap firmly over and over until
  its lights flash blue, then connect. It keeps one pairing, so the device it was paired with before has to pair again.
  Your app hears about it when pairing is needed: `Strap.onLinkProblem` with `.pairingNeeded`.
- **WHOOP 5.0 and MG only.** The WHOOP 4.0 speaks a different protocol and isn't supported.

## Quick start

From nothing to live heart rate:

```swift
import Gosling

// With a strap: scan, connect, and the hello runs by itself. Live heart rate needs no command.
let strap = Strap()   // keep it, and the browser, alive: a strap nobody holds is freed
strap.onHello = { hello in print(hello.serial, hello.firmware) }
strap.onHeartRate = { bpm, rr in print(bpm) }   // about once a second

let browser = StrapBrowser()
browser.onStrapFound = { device in
    browser.stop()
    strap.connect(to: device.identifier)
}
browser.start()

// Without one: replay a recorded session. No Bluetooth, same events.
let fixture = try Fixture.bundled("hello-session-20261213")
for await event in Simulator(fixture: fixture).replay() {
    print(event.direction, event.frame ?? event.text ?? "")
}
```

## ECG (MG only)

The strap's own statement of its model is the Device Information Service: on every connect gosling
reads it with plain GATT reads and publishes it as `strap.deviceInfo` (`onDeviceInfo` fires once per
field as the reads land). Gate on that first: the model number is the strap's own statement, and one
MG in the field carries a serial that did not start with `5AM`:

```swift
strap.onDeviceInfo = { info in
    guard info.model == .mg else { return }   // DIS says it is not an MG
    showEcgButton()                           // your own code
}
```

Before DIS has landed, or on a strap that does not expose it, `hello.model` is the fallback: the
serial prefix is how the strap says what it is: `.mg` for a serial starting `5AM`, `.fiveZero` for
`5AG`, and `.unknown` for anything else. Unknown is not MG, so keep MG-only features off until the
strap attests to it:

```swift
strap.onHello = { hello in
    let model = strap.deviceInfo?.model ?? hello.model   // DIS first, hello as the fallback
    guard model == .mg else { return }   // neither source says it is an MG
    showEcgButton()                      // your own code
}
```

A reading is a list of writes, in order: the wrist selection, the filtered-output gate, the raw-save
toggle, an offload abort (a running offload competes with the trace), then the ECG generation start.
The plans (`ecgStartPlan`, `ecgRestartPlan`, `ecgStopPlan`) are pure data that show the order; apps can't send raw
command numbers, so call the matching method for each step. Wait for each reply (matched by the sequence number
the method returns) before the next. Gosling does not sequence them itself.

```swift
// Start, in this order (what Strap.ecgStartPlan(wrist: .left) lists)
strap.selectEcgWrist(.left)        // 123
strap.setEcgFiltered(on: true)     // 139
strap.setEcgRawSave(on: true)      // 125
strap.abortHistoricalTransmits()   // 20
strap.controlEcg(.start)           // 124

// Stop, back to the strap's default state
strap.controlEcg(.stop)            // 124
strap.setEcgRawSave(on: false)     // 125
strap.setEcgFiltered(on: false)    // 139
```

Commands go out one at a time, and `strap.disconnect()` drops the ones still waiting. So after the stop writes, wait
for the reply to the last one (139) before you disconnect. Otherwise the strap may keep measuring.

The trace then arrives live: one type-0x2B frame a second, read by `RealtimeRawSample`, with 100 filtered
samples, contact quality, progress and heart rate. A reading takes about 30 seconds of steady contact, and
losing contact starts it over. Raw save stores the unfiltered 500 Hz trace (`RawEcgRecord`) for the next
history sync, along with raw optical and motion records, about 5 kB a second; leave 125 out if the live trace
is enough. Samples are in counts: the scale in millivolts is not known yet.

To restart a reading: `abortHistoricalTransmits()`, then `controlEcg(.restart)`. The wrist selection
stays on the strap. Whether raw save (125) does too was never measured, so send the stop writes when you are done.

Step counting doesn't need any of this: live steps already exist through `toggleLiveSteps(on:)` on
firmware 50.44 and newer.

## What's next

The open questions all need a strap: a revision-20 optical record from a night's sleep and an ECG recording of
a known signal, for the millivolt scale. Each one closes an entry in [UNKNOWNS.md](UNKNOWNS.md).

Not planned: WHOOP 4.0 support, health scoring (that's your app's job) and running off the main thread (hop
yourself).

## Credits

- **The rev-21 raw record's accelerometer layout** (4096 counts per g, the same axes as the stored gravity
  reading): noah ([@allen3clix](https://x.com/allen3clix)). Verified here on our own captures before it went
  in; see [UNKNOWNS.md](UNKNOWNS.md).
- **The real-time record's motion float read as heart rate, and the revision-17 ECG fields read on
  revision-21 motion records** (issues #1 and #2): Noah Byrnes ([@NoahByrnes](https://github.com/NoahByrnes)).
  Checked here on our own captures.
- **Command writes sent twice, the heart-rate flag bits, and the history and reconnect edge cases**
  (issues #3, #4 and #5): CreasyBear ([@CreasyBear](https://github.com/CreasyBear)).
- **SpO2 status codes and timing, the step counter's resets, offset 75, and the battery pack's event**
  (issue #6, checked against a second strap and the maker's own nightly figures), and **what the sleep
  state's low bits really track, plus the stale records after a storage pause** (issue #7, checked on our
  own captures): 0815120d1901 ([@0815120d1901](https://github.com/0815120d1901)).
- **The sub-second timestamp, the two-channel optical baseline, the ECG status fields, the revision-20
  layout and its light channels, and the config commands** (issue #8; what we could test is checked on our own captures): app610
  ([@app610](https://github.com/app610)). The per-second record figures quoted from outside come from
  digitalerdude's ([@digitalerdude](https://github.com/digitalerdude)) public WHOOP 5.0 capture (NOOP
  issue #103), and the channel-setting commands from NOOP's protocol docs.
- **The 5.0/MG's millisecond RR on 0x2A37**: from NOOP's `Whoop5RR` capture analysis. NOOP's field reports
  also confirmed two of the #5 fixes: stale notify subscriptions after a state restoration (their #613) and
  a reconnect left pending so it survives suspension (their #1413).

## Not affiliated

Gosling is an independent project. It isn't made, endorsed or supported by WHOOP, and "WHOOP" is
their trademark, used here only to say which straps Gosling works with. It talks to a strap you own, over
Bluetooth, and doesn't touch their app, servers or account.

## License

[PolyForm Noncommercial 1.0.0](LICENSE). Free for personal use, research, open-source projects and free
apps that make no money. Paid or commercial products need a separate license: ask @59n on GitHub.
