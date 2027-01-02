# AGENTS.md: integrating Gosling

You are integrating the Gosling package into an app (or extending the
package itself). This file is your onboarding: what to read, the invariants
that will bite you, and how to prove your work. Skim the README first for
the story, then work through this.

## What Gosling is

A Swift package (library product `Gosling`, iOS 16+ / macOS 13+) that speaks
the WHOOP 5.0 / MG strap's Bluetooth protocol: scanning, the hello
handshake, live heart rate, the raw waveform stream, the historical
offload and buzz/alarm. Every constant carries the measurement behind it.
v0.4.2.

## Read order

1. `README.md`: what's in the box, quick start, roadmap.
2. `MIGRATION.md`: concept map from raw CoreBluetooth and other
   clients. Start here if you maintain an
   older client.
   What each version added, changed and fixed is in `CHANGELOG.md`.
3. The documentation site (https://59n.github.io/gosling/documentation/gosling/),
   built from the doc comments and `Sources/Gosling/Gosling.docc`. Its
   protocol article (`Gosling.docc/Protocol.md`) is the wire in one page.
4. The doc comments on the types you touch. They are the source of truth
   for wire facts, and they say WHY, with the measurement.
5. `UNKNOWNS.md`: every open question, with what would settle it. CHECK IT before you
   "discover" something: several questions are already answered here, with
   the measurements that settled them.

## Wiring it up (the five-minute version)

```swift
import Gosling

let strap = Strap()                       // @MainActor; keep it in a property
strap.onPhase      = { phase in print(phase) }     // connecting/connected/reconnecting/failed
strap.onHello      = { hello in print(hello) }     // fires itself after connect
strap.onFrame      = { frame in print(frame) }     // every non-hello frame, parsed
strap.onHeartRate  = { bpm, rr in print(bpm) }     // live BPM via standard 0x2A37

let browser = StrapBrowser()              // keep it alive too
browser.onStrapFound = { device in
    browser.stop()
    strap.connect(to: device.identifier)
}
browser.start()
```

Reference integration in-repo: `Examples/ReferenceIntegration/
StrapAdapter.swift` folds a Strap and a StrapBrowser into one published
state value, the shape most apps want. Copy it and delete what you don't
need.

## Invariants that will bite you

- **`Strap` and `HistorySync` are `@MainActor`,** by design
  (CoreBluetooth's manager runs on the main queue). Hop to your own actor
  for off-main work; never spin a lock around Strap state. The parsers
  (`Frame`, the record types, `FrameAccumulator`), `Fixture` and
  `Simulator` are plain values you can use on any thread. `StrapBrowser`
  has no actor annotation, but its callbacks arrive on the main queue.
- **The hello fires itself.** Don't send cmd 0x91 yourself. And
  `autoClockOnHello` is load-bearing: an un-clocked 5.0 discards sensor
  data, so don't turn it off without replacing `setClock()`. The clock is
  set before `onHello` is called.
- **Route by frame type, not by characteristic.** In all our captures
  replies came on fd4b0003 and history and live streams on fd4b0005, but
  events came on both 0004 and 0005. fd4b0007 carries diagnostics that are
  not frames: Gosling keeps them out of the parser.
- **Live HR has two sources.** The standard Bluetooth Heart Rate service
  (0x2A37) gives it via `onHeartRate` with nothing to arm. After
  `armRealtimeHR()` the strap also pushes it as type-0x28 frames on the
  fd4b channels (`RealtimeSample`), which costs strap battery.
- **Arm order matters.** `armRawStream` sends five writes in a
  hardware-verified order (81 first, IMU selector 106 second). Don't
  reorder, and never add a write that outlives the stream (the wrist
  selection and raw-save toggle were removed for that reason); the doc comment on `armSequence` is the experiment record.
- **Reconnect cooldown is 30 seconds, measured.** Shorter buys a link that
  accepts writes and answers nothing. It's `LinkEtiquette.reconnectCooldown`.
- **History needs the ack loop.** `syncHistory()` runs the whole
  conversation; if you reimplement it, each burst must be ACKed (0x17) or
  the drain stalls. `stopAfterRecords` takes effect at the end of the burst
  that reaches it, so `recordCount` can pass the cap by less than a burst.
  `.stalled` means the strap went quiet: sync again later.
  `session.progress`, read at `.burstEnd`, says how far the download is.
- **An ack removes history from the strap, unless you ask otherwise.** `session.keepsRecords = true`, set right
  after `syncHistory()`, leaves it there for another app. Then the same records come again next time, and
  `isBookmarkBack` says whether it worked. Read "Reading without removing" in the `HistorySync` doc comment first.
  To stop such a session early set `stopAfterRecords = 0`, not `abort()`: in the middle of a burst the strap does not
  go back. Tried on one MG, not yet on a 5.0.
- **A link can be up and still give no live heart rate** (once, on a 5.0). Subscribing again or relaunching the app
  does not cure it, a new link does: `Strap.renewLink()`. Do not build it from `disconnect()`, a timer and
  `connect(to:)`: iOS can suspend the app in between. When to call it is the app's decision, because a strap that is
  not worn is silent too.
- **The strap must be paired.** Without a pairing the link comes up and the
  strap's own service refuses it: handle `Strap.onLinkProblem` with `.pairingNeeded`.

## Testing without a strap

The fixtures in `Sources/Gosling/Fixtures` are golden session captures
plus synthetic twins of the private health captures. Replay one
through `Simulator` (deterministic, no CoreBluetooth) and your integration
is testable in CI and on a desk:

```swift
let fixture = try Fixture.bundled("hello-session-20261213")
for await event in Simulator(fixture: fixture).replay() { print(event) }
```

SwiftPM gotchas already hit once, don't rediscover: fixture resources must
live under `Sources/Gosling/`, `Bundle.module` lookups need
`subdirectory: "Fixtures"`, and tools version must be 6.0.

## Extending the package

- New wire knowledge goes in the matching type's doc comment WITH its
  measurement (capture date, fixture, statistics). Evidence, not vibes.
  Never cite firmware internals (addresses, symbols, disassembly).
- New open questions go in `UNKNOWNS.md` in the same shape
  (what we saw, what would settle it).
- New public API needs a DocC-bar doc comment and a test. The bar: a
  stranger should be able to use it from the doc comment alone.
- A change an app can notice gets a line under the newest version in `Sources/Gosling/Gosling.docc/WhatsNew.md`, in
  plain words. `CHANGELOG.md` is an exact copy of that file: copy it over after every edit (a test compares them).
- Before committing: `swift build` (zero warnings) and `swift test`
  (all green). If you changed the transport, build the example
  app against the package too.

### The documentation site

The docs at https://59n.github.io/gosling/documentation/gosling/ are
DocC, built from the doc comments and `Sources/Gosling/Gosling.docc`
(the guides, and `Protocol.md`, the wire protocol in one page). There is
no separate markdown reference to keep in step: change the doc comment or
the article and the site follows on the next build.

The site does not rebuild by itself. It is a prebuilt copy on the
`gh-pages` branch of the public repo, served by GitHub Pages. After any
docs change that reaches public `main`:

1. Build it (macOS, from the package root, zero warnings expected):
   `swift package --allow-writing-to-directory ./site generate-documentation --target Gosling --experimental-skip-synthesized-symbols --disable-indexing --transform-for-static-hosting --hosting-base-path gosling --output-path ./site`
2. Copy `site/` into a checkout of `gh-pages`, keeping two files the
   build does not make: an empty `.nojekyll`, and the root `index.html`,
   which only redirects to `documentation/gosling/`.
3. Commit and push `gh-pages`. Pages republishes within a minute or two.

A symbol link (double backticks) to something that is not public, or to
a renamed method, is a build warning and renders as plain text. Fix the
link, or use single backticks for code that has no page.

## Audit checklist (from issues #1–#5)

Five outside reports in one day found bugs that every test here passed. Each came
from one of four habits. Check a change against all four before it lands.

- **Test a decoder against something outside this repo.** A test that copies
  the code's own reading of the bytes proves nothing (#4 read the 0x2A37 flags
  one bit low, and its test agreed). Use the spec, a real capture with a known
  answer, or another client's numbers, and say in the test which one it is.
- **Pull transport decisions into small types that tests can reach.** CoreBluetooth
  callbacks cannot run in `swift test`, so a decision made inside one never gets
  tested (#3 re-sent every command write). Make the decision a pure value or
  function (`CommandWriteQueue`, `ReconnectPolicy`, `NotifyPlan`), test that, and
  keep the callback a one-line caller.
- **A plausible number is not a match.** A value that looks like a heart rate
  can be the high byte of something else (#2). Accept a field only after it
  tracks a varying true value across captures, never because one reading
  looked right.
- **Branch on the record revision.** The same type byte carries different
  layouts in different revisions (#1). A decoder reads the revision first and
  refuses a revision it has not verified, rather than applying a known layout to it.

Two more from #5:

- **Nothing the strap frees may vanish.** Anything the history ack releases
  must reach the app, decoded or raw. A record Gosling cannot read is handed over
  as `.unparsedRecord`, never skipped, and every decoded one carries its whole
  frame as `rawFrame`. A new record type gets that property too, and a line in
  `StoredRecordBytesTests`.
- **Assume the app gets suspended.** A timer stops while iOS suspends the app.
  Anything that must happen while the app sleeps has to be something
  CoreBluetooth holds for us (a pending connect), not an `asyncAfter`.

## What Gosling is not

Health logic (your app's job), WHOOP 4.0 (different wire), threading beyond
main (hop yourself), a schema file (the doc comments ARE the schema).