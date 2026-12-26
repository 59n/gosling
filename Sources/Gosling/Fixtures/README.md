# Fixtures

Golden captures: recorded BLE sessions, shipped with the package
so anyone can build and test against them without owning a strap.

## The JSON schema

One JSON file per session:

```json
{
  "session": "2026-12-13 01:24:26 +0100",
  "strap": {
    "serial": "0000000000",
    "firmware": "50.44.1.0",
    "batteryPercent": 74.4,
    "locked": false
  },
  "events": [
    {
      "direction": "tx",
      "cmd": "0x91",
      "frame": "aa 01 08 00 00 01 e6 71 23 00 91 03 2d 35 90 62",
      "note": "client hello: wakes the strap, starts the session"
    }
  ]
}
```

- **`session`**: when the session happened, as printed in the log header.
- **`strap`**: what the strap said about itself, taken from the decoded
  hello. Absent when the session never got that far (or the log is a
  console log without a frame hello).
  - `serial`, `firmware`: from the hello reply.
  - `batteryPercent`: null when the session did not report one.
  - `locked`: true when the hello reported LOCKED. A LOCKED strap answers
    the hello and refuses history and live streams; an UNLOCKED one serves
    them.
- **`events`**: the recorded traffic, in order. Every field except `note`
  is optional on console events:
  - `direction`: `"tx"` (written to the strap), `"rx"` (received from the
    strap), or `"console"` (a debug-console text line; console sessions
    have no frames).
  - `cmd`: the command byte as seen in the log (`"0x91"`). Null when the
    line carried no command.
  - `frame`: the raw bytes, space-separated hex, as the strap sent
    them, except that hello replies have the serial and the strap signature
    zeroed and their CRC32 redone (both identify one strap; do the same for
    any new fixture). This is the golden part: tests assert every frame decodes
    with both CRCs intact. Null on console events.
  - `text`: the console's words, for console events. Null otherwise.
  - `note`: what the session tool (or the person running it) said about the
    event: `"hello serial=..."`, `"strap is back, reconnecting"`. This is
    where each fixture's story lives.

## The bundled fixtures

| File | What it captures |
|------|------------------|
| `hello-session-20261213.json` | The hello handshake: client hello, the PENDING-then-SUCCESS reply pair, the advertising-name request. UNLOCKED, fw 50.44.1.0, battery 74.4%. |
| `link-drop-reconnect.json` | The strap walking away (rebooting), coming back, the client reconnecting, and a hello answering LOCKED. |
| `locked-hello.json` | A hello from a LOCKED strap: it answers the hello and refuses history and live streams. |
| `live-steps-20261215.json` | Live step-count packets from a 90-second test on the wrist. |
| `r22-records-20261215.json` | A history sync carrying revision-22 records (marker 0x16): the first three of a 309-frame drain. |
| `synthetic-historical-record.json` | Synthetic twin of the Dec 14 night capture: a two-RR night record (HR 58) and a no-beat off-wrist record. |
| `synthetic-realtime-ppg.json` | Synthetic twin of the Dec 14 night optical bursts: full 24-sample PPG bursts from two different bursts, showing the per-burst-constant raw pair differs between them. |
| `synthetic-sleep-stages.json` | Synthetic twin of the Dec 15 overnight wear: six 0x12 records through the written-down sleep schedule, including an SpO2 burst's status-code head (20) and percentage tail (100). |
| `synthetic-ecg.json` | Synthetic twin of the Dec 15 finger-on ECG capture: the hello exchange, a zero-sample 0x10 frame, a 245-sample content frame, and a 0x11 filtered-ECG frame. |

## The private fixtures

Four real captures carry wearer health data (a night's heart rate, a
night's sleep stages, optical bursts, finger-on ECG), so they live in
the gitignored `PrivateFixtures/` folder instead of the bundle:
`overnight-historical-record`, `overnight-realtime-ppg`,
`overnight-20261215-sleep-spo2`, `ecg-finger3`. The golden tests read
them via `Fixture.bundledOrPrivate` and skip when they are absent, so
a fresh clone still runs everything that matters against the synthetic
twins. `SyntheticFixtureTests` pins the twins to the same attested
golden values the real captures established.

Regenerate the synthetic fixtures after changing a layout:

```sh
python3 Scripts/make_synthetic_fixtures.py
```

Each generated fixture carries `"synthetic": true` in its JSON.

## Making more

Fixtures are cut from session logs by an extractor that
attaches the tool's annotation lines as notes, and windows big sessions
down with `--first`, `--last`, or `--grep PATTERN --around N`. A full
capture session runs thousands of frames; fixtures keep the interesting
window, not all of it.