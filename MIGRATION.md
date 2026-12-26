# Migrating to Gosling

Two audiences land here. Pick yours.

Scope, plainly: gosling is WHOOP 5.0/MG only. Frame revision 0x01 is
the 5.0/MG generation; the 4.0 wire differs, so migrating a 4.0 client to gosling is
not currently possible. That is a documented gap, not an oversight.

## From raw CoreBluetooth

If you already speak CBPeripheral and want the strap's behavior baked in
instead of rediscovered, this is the whole migration:

```swift
import Gosling

// 1. Find straps (filters on the strap's service UUID for you).
let browser = StrapBrowser()
browser.onStrapFound = { device in
    strap.connect(to: device.identifier)
}
browser.start()

// 2. Connect. The hello handshake fires itself; the strap's entire
//    identity (serial, firmware, battery, lock state) lands in one value.
let strap = Strap()
strap.onHello = { hello in print(hello.serial, hello.firmware) }
strap.onFrame = { frame in /* every later frame, parsed */ }
strap.onHeartRate = { bpm, rr in /* live BPM, ~1 Hz, standard 0x2A37 */ }

// 3. Ask the strap to do things. All of these are one-liners:
strap.armRealtimeHR()          // start the live HR stream
strap.armRawStream()           // start the type-0x2B waveform flood
strap.setClock()               // clock it (an un-clocked 5.0 banks nothing)
let session = strap.syncHistory()   // the whole offload conversation, automatic
strap.buzz(loops: 3)           // the motor
strap.armAlarm(at: date)       // the alarm
```

What you stop writing by hand: service/characteristic discovery, the
fd4b UUID map, frame building + CRC16/CRC32, MTU-fragment reassembly, the
hello ritual, the 30-second reconnect cooldown, the write-refusal retry,
the history ack loop. Every one of those was measured on the test strap
and is now a constant or a method here (see `LinkEtiquette`, `Errors`,
and the doc comments).

### Idiom by idiom

What each thing you write by hand today becomes:

| Your code today | In Gosling |
| --- | --- |
| `centralManager(_:didDiscover:)` + UUID filter | `StrapBrowser.onStrapFound` (the service filter is built in) |
| `didConnect` / `didFailToConnect` / `didDisconnect` handling | `Strap.onPhase` (`.connecting`, `.connected`, `.reconnecting(after:)`, `.failed`, `.disconnected`) or reading `Strap.phase` directly |
| `didUpdateValueFor` + per-characteristic routing by UUID | one `Strap.onFrame`; the routing already happened, and `frame.kind` tells you what it is |
| Manual MTU reassembly (`didWriteValueFor` partial frames, length tracking) | `FrameAccumulator`, one per characteristic, inside `Strap`; you only see whole `Frame`s |
| The 0x91 hello ritual (write, wait PENDING, wait SUCCESS, parse 128 bytes) | Automatic on write-characteristic discovery; the result is `Strap.onHello` |
| Live HR from the 0x2A37 profile (indirect + direct RR forms) | `Strap.onHeartRate(bpm, rr)`; `armRealtimeHR()` asks the strap for the other live path |
| R-R intervals from the wire | Live path: the second value of `Strap.onHeartRate` (ms, parsed by `HeartRateMeasurement.parse`). Historical drain: `HistoricalRecord.rrIntervals` |
| The history offload conversation (0x14 abort, 0x22 range, 0x16 trigger, 0x17 acks, burst framing) | `Strap.syncHistory()` -> `HistorySync`; events arrive on `session.onEvent` |
| Backfilling weeks in sittings | `session.stopAfterRecords = N`, then sync again next sitting (see the `HistorySync` doc comment) |
| Alarm + buzz + clock writes | `armAlarm(at:)`, `buzz(loops:)`, `setClock()` |
| The 0x2B raw waveform flood | `armRawStream()` / `stopRawStream()`; records arrive as `RealtimeRawSample`; on revision 21 (motion, what our straps send) read `params`, since `samples` is revision 17 only |
| Write-refusal retry logic | Inside `Strap` (`Errors.writeNeverLanded`, `LinkEtiquette`); `onWriteRefusal` only if you want to see it |
| Reconnect timers with magic constants | Inside `Strap`, with the measured cooldown (`LinkEtiquette.reconnectCooldown`, 30s) |
| `CBCentralManagerOptionRestoreIdentifierKey` + `willRestoreState` reattachment | `Strap(restoreIdentifier: "com.example.strap")`; adoption, resubscribe and reconnect happen for you (see the Background use article) |

**No strap on hand?** `Simulator.replay(fixture)` streams a recorded
session as if the strap were live, with no CoreBluetooth anywhere. Build
and test your app against the golden fixtures in `Sources/Gosling/
Fixtures`.

### The adapter shape

The recommended shape (the one `Examples/ReferenceIntegration/
StrapAdapter.swift` shows): one adapter
object owns the `Strap` and the `StrapBrowser`, folds every callback into
a single published state value, and the screens just read that state. Do
not scatter the callbacks across views; strap state outlives screens, and
one fold point is the only place "when X arrives, update Y" ever lives.

### Persistence

Gosling hands you parsed records; the store is yours. The mapping from
record to store, as recommended (and as the reference adapter's `ingest`
sinks it):

| Record | Persist | Why |
| --- | --- | --- |
| `DataPacket` (historical) | `(unixTime, heartRate, rrIntervals, gravity, motionIntensity, temperatures, sleepState, undecodedTail)` | The one row per second the strap banks. Keep the raw tail alongside your decoded columns: it may gain fields, and old rows should stay re-decodable |
| `DataPacket` (real-time, 0x2F/0x1a) | `(unixTime, ppgBaseCode, ppgDeltas, motionIntensity)` | The PPG bursts are rare and big; one row per burst, never one per sample |
| `RealtimeSample` (0x28) | Usually not: it is live-only HR, gone when the link is | Persist it only if you want a live-session log |
| `RealtimeRawSample` (0x2B) | `(strapSeconds, revision, params)` as a blob | `params` holds the whole record on every revision; `samples` is empty on revision 21. One row per record, never one per sample |
| `Hello` | One row keyed by serial | Identity is stable; battery/firmware in the same table is fine but will go stale |
| `Event` / `historyEvent` | Diagnostic log at most | They are session plumbing, not user data |

Rule of thumb: append `(timestamp, decoded fields, raw bytes)` and let a
later migration re-decode the raw. Never let gosling's decode be the only
copy of a byte the strap sent.

## From other clients

They parsed the wire, and so does Gosling. What it adds: measured link
etiquette constants, the hello's lock-state field, and golden fixtures as
proof. If a claim in the doc comments matters to you, its comment says what
attests it, and `UNKNOWNS.md` lists what is still open.

## Invariants

What an agent migrating a client can lean on without re-measuring:

- **Every callback lands on the main actor.** `Strap` is `@MainActor`;
  its closures fire on main. Your fold code needs no dispatch.
- **A `Frame` is whole or it does not exist.** CRC16 covers the header,
  CRC32 the payload; a corrupt notification never becomes a `Frame`.
  Reassembly is per-characteristic inside `Strap`, so interleaved
  notifications cannot splice into one another.
- **The hello fires once per connection**, automatically, the moment the
  write characteristic is ready. A reconnect resets it and it fires
  again. You never send the hello yourself.
- **A dropped link reconnects itself** by itself: at once if the link had
  been up for 30 seconds, otherwise after the measured 30-second cooldown
  (`LinkEtiquette.reconnectCooldown`), same peripheral object,
  fresh hello. `disconnect()` is the only way out; `autoReconnect = false`
  turns the drop into a plain `.disconnected`.
- **Stopping a history session never loses records.** The strap frees
  banked records only on an ack, so `abort()`, a cap, or a dropped link
  all leave the un-acked remainder for the next `syncHistory()`. Stopping
  is safe at any moment, and the next session resumes exactly where the
  stopped one left off.
- **A damaged burst ends the session unacked.** `.burstDamaged` means call
  `syncHistory()` again: the strap resends the burst, so skip records you
  already stored (`recordIndex` tells them apart). Damaged a second time, it
  is acked and only the raw bytes in `.damagedFrame` remain.
- **An un-clocked strap banks nothing**, so hello triggers a clock write
  unless `autoClockOnHello = false`.
- **The strap holds ONE BLE connection** (measured on the test strap):
  a second central is refused until the first lets go. Apps that share a
  strap need one connection object, not one per screen.
- **`phase` is readable, never stale.** Read it when a screen appears;
  it already reflects the current connection. Transitions fire through
  `onPhase` exactly once each: identical consecutive sets are no-ops.
- **Every constant carries its measurement.** If a doc comment states a
  number, the evidence that produced it is in the comment or in
  `UNKNOWNS.md`. Nothing here is folklore.

## What Gosling is not

- Not a health-logic library. It hands you parsed records; your app decides
  what a recovery score is.
- Not 4.0. Frame revision 0x01 is the 5.0/MG generation; the 4.0 wire
  differs and is out of scope.
- Not thread-safe beyond main. The whole `Strap` is `@MainActor`; hop
  yourself.