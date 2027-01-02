# Migrating to Gosling

Three audiences land here. Pick yours.

Scope, plainly: gosling is WHOOP 5.0/MG only. Frame revision 0x01 is
the 5.0/MG generation; the 4.0 wire differs, so migrating a 4.0 client to gosling is
not currently possible. That is a documented gap, not an oversight.

## From Gosling 0.3.8 or earlier

Most apps compile unchanged. These points can need a change:

- **`HistorySync.Event` has a new case, `.stalled`**: the strap went quiet and the sync ended. A `switch` over every
  case needs it. Nothing is lost, sync again later.
- **`.superseded` has a wider meaning.** It also arrives when `abortHistoricalTransmits()` or `armRawStream(members:)`
  stops an open sync.
- **`stopAfterRecords` finishes its burst**, so `recordCount` can pass it by less than one burst.
- **Two stored records are equal only when their whole frames are**, unknown bytes and checksum included. To find the
  same record twice, compare its kind, `recordIndex` and time together. Never `recordIndex` alone: every kind of record
  of one second has the same one.
- **A raw ECG record that is cut short arrives as `.unparsedRecord`.** Earlier versions decoded part of it.
- **`FrameAccumulator.consume(_:)` returns only frames with a correct CRC32.**
- **The clock is set before `onHello`**, and `connect(to:)` works again after a drop or a failure.
- **`connect(to:)` with another strap now switches to it.** It used to do nothing. If you connect from
  `onStrapFound`, stop the browser first, or a second strap in range takes over the connection.
- **Commands wait for each other, and `disconnect()` drops the ones still waiting.** Wait for the reply to the last
  one (an ECG stop, `disarmAlarm()`) before you disconnect.
- **A sync reports only bursts whose START it saw.** Left-over records of an earlier sync still reach `Strap.onFrame`.
- **`syncHistory()` without a link ends with `.linkDropped`.**
- **Event frames under 24 bytes and live-steps packets under 36 bytes give nil.** No strap has sent one.
- **Some names changed.** The old ones still work and the compiler points to the new ones.

New and optional, nothing to change for it: download progress (`HistorySync.progress`) and leaving the history on
the strap (`HistorySync.keepsRecords`). Every version's changes are in [CHANGELOG.md](CHANGELOG.md).

## From raw CoreBluetooth

If you already speak CBPeripheral and want the strap's behavior baked in
instead of rediscovered, this is the whole migration:

```swift
import Gosling

// 1. The strap. The hello handshake fires itself; the strap's entire
//    identity (serial, firmware, battery, lock state) lands in one value.
//    Keep the strap and the browser alive, for example as properties.
let strap = Strap()
strap.onHello = { hello in print(hello.serial, hello.firmware) }
strap.onFrame = { frame in /* every later frame, parsed */ }
strap.onHeartRate = { bpm, rr in /* live BPM, ~1 Hz, standard 0x2A37 */ }

// 2. Find it (filters on the strap's service UUID for you) and connect.
let browser = StrapBrowser()
browser.onStrapFound = { device in
    browser.stop()
    strap.connect(to: device.identifier)
}
browser.start()

// 3. Once onHello has fired, ask the strap to do things. All one-liners:
strap.armRealtimeHR()          // a second live HR stream (0x28); onHeartRate needs nothing
strap.armRawStream()           // start the type-0x2B waveform flood
strap.setClock()               // already done before onHello; only to set it again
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
| Backfilling weeks in sittings | `session.stopAfterRecords = N` (it stops at the end of the burst that reaches N), then sync again next sitting (see the `HistorySync` doc comment) |
| Working out how far a download is from the 0x22 reply | `session.progress` (`fraction`, `historyLeft`), read at `.burstEnd` |
| Leaving the history on the strap for another app | `session.keepsRecords = true` right after `syncHistory()`; skip the records you already have (new, see the `HistorySync` doc comment) |
| Alarm + buzz + clock writes | `armAlarm(at:)`, `buzz(loops:)`, `setClock()` |
| The 0x2B raw waveform flood | `armRawStream()` / `stopRawStream()`; records arrive as `RealtimeRawSample`; on revision 21 (motion, what our straps send) read `params`, since `samples` is revision 17 only |
| Write-refusal retry logic | Inside `Strap` (`StrapError.writeNeverLanded`, `LinkEtiquette`); `onWriteRefusal` only if you want to see it |
| Reconnect timers with magic constants | Inside `Strap`, with the measured cooldown (`LinkEtiquette.reconnectCooldown`, 30s) |
| `CBCentralManagerOptionRestoreIdentifierKey` + `willRestoreState` reattachment | `Strap(restoreIdentifier: "com.example.strap")`; adoption, resubscribe and reconnect happen for you (see the Background use article) |

**No strap on hand?** `Simulator(fixture: fixture).replay()` streams a recorded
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
| `DataPacket` (historical) | `(recordIndex, unixTime, heartRate, rrIntervals, gravity, motionIntensity, temperatures, sleepState, rawFrame)` | The one row per second the strap banks. Keep `rawFrame` (124 bytes) alongside your decoded columns: `Frame(rawFrame)?.dataPacket` reads it again when a later version knows more fields |
| `DataPacket` (real-time, 0x2F/0x1a) | `(recordIndex, unixTime, ppgBaseCode, ppgDeltas, motionIntensity, rawFrame)` | The PPG bursts are rare and big; one row per burst, never one per sample |
| `.unparsedRecord` / `.damagedFrame` | The raw bytes, always | The ack frees them on the strap. An ECG reading with raw save on brings two unparsed records a second (revisions 20 and 21); `OpticalRecord(frame:)` reads the first |
| `RealtimeSample` (0x28) | Usually not: it is live-only HR, gone when the link is | Persist it only if you want a live-session log |
| `RealtimeRawSample` (0x2B) | `(strapSeconds, revision, params)` as a blob | `params` holds the whole record on every revision; `samples` is empty on revision 21. One row per record, never one per sample |
| `Hello` | One row keyed by serial | Identity is stable; battery/firmware in the same table is fine but will go stale |
| `EventPacket` (0x30) / `HistoryEvent` (0x31) | `EventPacket`s your app uses, such as on and off the wrist; otherwise a diagnostic log at most | `HistoryEvent` is session plumbing, not user data |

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

- **Every callback lands on the main actor.** `Strap` and `HistorySync` are
  `@MainActor`; their closures fire on main, and so do `StrapBrowser`'s. Your fold code needs no dispatch.
- **A `Frame` is whole or it does not exist.** CRC16 covers the header,
  CRC32 the payload; a corrupt notification never becomes a `Frame`.
  Reassembly is per-characteristic inside `Strap`, so interleaved
  notifications cannot splice into one another.
- **The hello fires once per connection**, automatically, the moment the
  write characteristic is ready. It is sent again only while it goes unanswered. A reconnect resets it and it fires
  again. You never send the hello yourself.
- **A dropped link reconnects by itself:** at once if the link had
  been up for 30 seconds, otherwise after the measured 30-second cooldown
  (`LinkEtiquette.reconnectCooldown`), same peripheral object,
  fresh hello. `disconnect()` is the only way out; `autoReconnect = false`
  turns the drop into a plain `.disconnected`, after which `connect(to:)`
  works again.
- **A link that is up but gives no heart rate** can be replaced with
  `Strap.renewLink()`, which waits until the system has let go of the old one.
- **An unpaired strap is reported.** The strap refuses its own service until
  it is paired; `Strap.onLinkProblem` with `.pairingNeeded` tells your app, so it can ask the wearer to
  put the strap in pairing mode.
- **Stopping a history session never loses records.** The strap frees
  banked records only on an ack, so `abort()`, a cap, or a dropped link
  all leave the un-acked remainder for the next `syncHistory()`. Stopping
  is safe at any moment, and the next session resumes exactly where the
  stopped one left off. With `keepsRecords` on, end it early with
  `stopAfterRecords = 0`: the next one then starts from the beginning again. After `abort()` or a dropped link it goes
  on from where it was. A cap acts at the end of the burst that reaches it, so
  `recordCount` can end up past it by less than one burst.
- **A silent strap ends in an event, not a hang.** When the strap goes quiet
  during a sync the session reports `.stalled`; sync again later.
- **A damaged burst ends the session unacked.** `.burstDamaged` means call
  `syncHistory()` again: the strap resends the burst, so skip records you
  already stored (same kind, `recordIndex` and time). Damaged a second time, it
  is acked and only the raw bytes in `.damagedFrame` remain.
- **An un-clocked strap banks nothing**, so the clock is set right after the
  hello, before `onHello` is called, unless `autoClockOnHello = false`.
- **The strap holds ONE BLE connection** (measured on the test strap):
  a second central is refused until the first lets go. Apps that share a
  strap need one connection object, not one per screen.
- **Commands go out one at a time**, each after the strap has confirmed the
  write before it, and `disconnect()` drops the ones still waiting. When the
  last command matters (an ECG stop, `disarmAlarm()`), wait for its reply on
  `onFrame` before you disconnect.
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
- Not thread-safe beyond main. `Strap` and `HistorySync` are `@MainActor`;
  hop yourself. The parsers are plain values and work on any thread.