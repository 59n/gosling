# The wire protocol

The 5.0 and MG strap protocol, as Gosling speaks it.

Everything Gosling knows about the wire, in one place: the Bluetooth services, the frame format, every
command Gosling sends, every packet the strap sends back, and how a history sync runs. Each fact here was
measured on our own straps (a 5.0 and an MG, firmware 50.43.2 and 50.44.1.0) and is pinned by a
test or a fixture in this repo. What is still unknown is in [UNKNOWNS.md](https://github.com/59n/gosling/blob/main/UNKNOWNS.md); the
Swift types built on top of it are documented on their own pages here.

Byte offsets are **frame offsets** (counted from the first byte, `0xAA`) unless a table says otherwise.
Multi-byte numbers are little-endian.

## Bluetooth services

The strap's own service is `fd4b0001-cce1-4033-93ce-002d5875f58a`. Its characteristics share the same
base UUID, differing only in the first group:

| Characteristic | Direction | Used for |
|---|---|---|
| `fd4b0002` | write | commands to the strap (`Channel.commandToStrap`) |
| `fd4b0003` | notify | replies to commands |
| `fd4b0004` | notify | events |
| `fd4b0005` | notify | sensor data: history records, live streams |
| `fd4b0007` | notify | memory-fault reports |
| `fd4b0008` | write | the debug console's input |
| `fd4b0009` | notify | the debug console's output (ASCII log lines) |

Which notify characteristic carries a given frame is **not predictable**: hello replies usually ride
`fd4b0003`, but live streams, events and history records can arrive on any of them. Subscribe to all of
them and route by the frame's type byte, never by the characteristic.

The strap also exposes three standard Bluetooth services, readable without bonding:

| Service | Characteristic | Content |
|---|---|---|
| Heart Rate `180D` | `2A37` Heart Rate Measurement | live heart rate at about 1 Hz, with R-R intervals (see The standard services below) |
| Device Information `180A` | `2A24` model, `2A25` serial, `2A26` firmware, `2A27` hardware, `2A29` manufacturer | plain reads |
| Battery `180F` | `2A19` Battery Level | state of charge in percent, readable and notifying |

## Frame format

Every message on the fd4b characteristics, in both directions, is one frame:

| Offset | Size | Field |
|---|---|---|
| 0 | 1 | Start of frame, always `0xAA` |
| 1 | 1 | Revision, `0x01` on the 5.0/MG |
| 2–3 | 2 | Length: bytes from offset 8 to the end, CRC32 included |
| 4–5 | 2 | Routing: wire bytes `00 01` app → strap, `01 00` strap → app |
| 6–7 | 2 | Header CRC: CRC-16/MODBUS over bytes 0–5 |
| 8 | 1 | Type (below) |
| 9 | 1 | Sequence number (wraps at 255) |
| 10 | 1 | Command code (commands and replies only; on pushes the payload starts here) |
| 11… | N | Parameters |
| last 4 | 4 | CRC-32 (zlib) over bytes 8 to end − 4 |

So a frame is 8 header bytes, the payload, and a 4-byte CRC: total length = Length + 8.

- **Padding.** The strap rejects a command whose payload (type + sequence + code + parameters) is not a
  multiple of 4 bytes. `Frame.build` zero-pads it.
- **Fragmentation.** A frame longer than the link's MTU arrives split across several notifications on
  the same characteristic. Gosling reassembles by length (`FrameAccumulator`) and drops anything that
  fails either CRC. In 628 captures (73,939 frames) not one reassembled frame failed its CRC.

| Type | Name | Direction |
|---|---|---|
| `0x23` | command | app → strap |
| `0x24` | reply | strap → app |
| `0x28` | live heart rate (realtime data) | strap → app |
| `0x29` | live steps (firmware 50.44 and later) | strap → app |
| `0x2B` | live raw sensor record | strap → app |
| `0x2F` | stored record (history) | strap → app |
| `0x30` | event | strap → app |
| `0x31` | history sync marker | strap → app |
| `0x32` | console log line (ASCII) | strap → app |

One more type, `0x36`, occurs in two CRC-valid frames across our captures; its meaning is unknown and
Gosling does not decode it. No frame of type `0x26` or `0x38`, and no frame shorter than 15 bytes,
appears in any of our captures.

## Talking to the strap: commands and replies

A command is a type-`0x23` frame: sequence number, command code, parameters. Gosling numbers its
commands from 0 per connection and writes them **with response** to `fd4b0002`.

A reply is a type-`0x24` frame whose parameters start with two bytes: the **echoed sequence number** of
the command it answers, then a **result byte** (`0x01` success). The rest is the body.

**Two-step replies.** Some commands are answered twice: first an interim reply with result `0x02`, then
the real answer with result `0x01` and the body. In 626 of 628 captures the hello (`0x91`) and
GET_DATA_RANGE (`0x22`) were answered this way. A client must match a reply to its command by the echoed
sequence number and treat result `0x02` as "not yet", not as an answer.

### Commands Gosling sends

| Code | Name | Parameters | Gosling API |
|---|---|---|---|
| `0x91` (145) | hello | fixed 16-byte frame, `03` | sent automatically on connect |
| `0x0A` (10) | SET_CLOCK | unix seconds u32, then 4 zero bytes | `setClock(to:)`, automatic after hello |
| `0x0B` (11) | GET_CLOCK | none | `setClock(to:)` reads back |
| `0x03` (3) | TOGGLE_REALTIME_HR | `01` on, `00` off | `armRealtimeHR()`, `disarmRealtimeHR()` |
| `0xA0` (160) | TOGGLE_REALTIME_STEPS | `01` on, `00` off | `toggleLiveSteps(on:)` |
| `0x51` (81) | START_RAW_DATA | `01` | `armRawStream()`, which also sends 139, 20 and 124 |
| `0x52` (82) | STOP_RAW_DATA | `01` | `stopRawStream()` |
| `0x6A` (106) | IMU selector | `01 01` on, `01 00` off | part of the raw-stream calls |
| `0x14` (20) | ABORT_HISTORICAL_TRANSMITS | `00` | `abortHistoricalTransmits()`, sync start |
| `0x22` (34) | GET_DATA_RANGE | none | sync start |
| `0x16` (22) | SEND_HISTORICAL_DATA | `00` (an empty body serves zero records) | sync start |
| `0x17` (23) | HISTORICAL_DATA_RESULT (the ack) | 9 bytes, see History sync below | after each burst |
| `0x13` (19) | run haptics | 12-byte pattern, revision `01` | `buzz(loops:)` |
| `0x7A` (122) | STOP_HAPTICS | `00` | `stopBuzz()` |
| `0x42` (66) | SET_ALARM_TIME | revision 4, 20 bytes | `armAlarm(at:alarmId:buzz:)` |
| `0x43` (67) | GET_ALARM_TIME | `01` | `readArmedAlarm()` |
| `0x44` (68) | RUN_ALARM | `02, alarmId` | `runAlarm(alarmId:)` |
| `0x45` (69) | DISABLE_ALARM | `02 FF` | `disarmAlarm()` |
| `0x7B` (123) | SELECT_ECG_WRIST | `01, wrist` | `selectEcgWrist(_:)` (MG) |
| `0x8B` (139) | filtered-ECG gate | `01, on` | `setEcgFiltered(on:)` (MG) |
| `0x7D` (125) | raw-ECG save | `01, on` | `setEcgRawSave(on:)` (MG) |
| `0x7C` (124) | ECG generation | `01`, then `01` stop / `02` start / `03` restart | `controlEcg(_:)` (MG) |

The 4.0's haptics command (79) is refused by the 5.0/MG with result `0x03`; `0x13` is the right one.

## The connect sequence

1. Connect, discover the fd4b service and the three standard ones.
2. Subscribe to every notify characteristic listed under Bluetooth services, including `2A37`
   and `2A19`.
3. Write the hello (`0x91`) **with response**. The strap answers (after an interim reply, see
   the two-step replies above) with a 128-byte reply carrying its identity:
   serial, firmware version, battery (tenths of a percent, u32), charging, a version hash (the same
   on every strap with that firmware), a strap signature (unique to the strap: treat it like the serial), whether it is on the wrist and, in revision-3 replies of at least 111 bytes, the
   **lock state**.
4. Set the clock (`0x0A`). An un-clocked 5.0 refuses to store sensor data at all.

## History sync

The strap keeps about 20 days of one-second records in flash. A sync drains them:

1. `0x14 00`: abort any half-finished dump.
2. `0x22`: ask what is stored.
3. `0x16 00`: start the dump.
4. The strap sends a **burst**: a `0x31` START marker, about 50 stored records (`0x2F`), then a `0x31`
   END marker.
5. The app **acks** the burst with `0x17`. The ack's 9 parameter bytes are `01`, then the END marker's
   4 sector bytes and 4 offset bytes, copied raw. The ack is what makes the strap send the next burst,
   and it is also what lets the strap free those records: **ack only what you have stored**.
6. Repeat until a `0x31` COMPLETE marker.

The `0x31` marker (offsets from frame offset 8):

| Inner offset | Field |
|---|---|
| 0 | type `0x31` |
| 1 | the strap's sequence |
| 2 | 1 START, 2 END, 3 COMPLETE |
| 3–6 | unix seconds |
| 13–16 | sector bytes (END only) |
| 17–20 | offset bytes (END only) |

A burst that arrives with a damaged frame is not acked: Gosling hands the raw bytes over, ends the session and
reports `HistorySync.Event.burstDamaged`, and the next sync gets the burst again. If the same burst is damaged a
second time it is acked, so one bad record cannot block the history for good.

Stopping early (`0x14`, a dropped link) is non-destructive: everything not acked stays on the strap and
comes again next sync.

## Packets the strap sends

**Events (`0x30`).** Pushed unprompted, some in pairs about two seconds after a connect:

| Offset | Field |
|---|---|
| 10–11 | event code |
| 12–15 | unix seconds |
| 16–17 | the strap's event counter |
| 18–19 | body length |
| 20… | body |

**Battery pack (event `0x6D`).** Reported from a second 5.0 strap with a battery pack (issue #6): pushed
when the pack is plugged in and then every ~10 minutes while it stays attached, always next to event
`0x14`; events `0x15` and `0x16` fire when the pack is plugged in and removed. The body as reported: revision
at 20, the pack's Bluetooth address at 21–26, its ASCII name at 27–42, and its **charge level at 43–44, u16
LE, tenths of a percent** (`4e 03` = 84.6%). Our strap, which has never had a pack on it, sends the same
event with a 28-byte body: revision 1 at 20 and zeros through 44. The same report has command `0x97` (151)
with body `01` answering with the same data; Gosling does not send it.

**Console lines (`0x32`).** ASCII text from the strap's debug log, on `fd4b0009` and others. Useful for
diagnosis ("Live Steps Data On", pairing results); not a stable interface.

## Stored records (type 0x2F)

Byte 9 is the **record revision**. Gosling decodes these:

| Byte 9 | Record | Size | Gosling type |
|---|---|---|---|
| `0x12` (18) | one second of summary | 124 | `HistoricalRecord` |
| `0x1A` (26) | one second of optical waveform | 88 | `RealtimeRecord` |
| `0x16` (22) | revision-22 sensor record | 188 | `PublishedRecord` |
| `0x11` (17) | filtered ECG (MG) | 240 | `PublishedRecord` |
| `0x10` (16) | raw ECG (MG) | 1584 | `RawEcgRecord` |
| `0x14` (20) | raw optical | 2140 | `OpticalRecord`, from an unparsed record |

Any other revision is handed to the app raw (`HistorySync.Event.unparsedRecord`), never dropped. Our own
history has also carried revisions 20 (raw optical) and 21 (motion sensors, the same layout as the live
raw stream), 1,385 of each, one per second, from times when raw data was being stored.

**Revision 20, raw optical.** Layout reported by app610 (issue #8), checked on our 1,385 records: 2,140 bytes,
made of a 26-byte header, five 422-byte blocks (a 21-byte head, slot A 50 × i32, slot B 50 × i32, one zero
byte) and the CRC. Header byte 23 is the sample rate, 25 in all of ours. Blocks 0, 3 and 4 hold 25 samples
per slot, blocks 1 and 2 are empty, and block 3 has zero LED drive. By app610's account block 0 is green,
block 1 red, block 2 infrared, block 3 a dark reference and block 4 unidentified; red and infrared fill by
themselves only in ~30 s bursts during sleep, in step with the SpO2 bursts. The channel settings in our
records match that map, but none of ours were recorded asleep, so the colours rest on app610's strap. The
full layout and evidence are in UNKNOWNS.md.

### Revision 18: the per-second summary

| Offset | Size | Field |
|---|---|---|
| 11–14 | 4 | record index (monotonic) |
| 15–18 | 4 | unix seconds |
| 19–20 | 2 | sub-second stamp, 32,768ths of a second |
| 22 | 1 | heart rate, bpm (0 = no reading, e.g. off the wrist) |
| 23 | 1 | number of R-R intervals (0–4) |
| 24–31 | 2 each | R-R intervals, **milliseconds** |
| 41–44 | f32 | motion intensity (tracks movement; unit not pinned) |
| 45–56 | 3 × f32 | gravity vector x, y, z, g |
| 57–58 | 2 | running step counter, resets to 0 (see below) |
| 63 | 1 | activity class: 1 walk, 2 run (steps rise 1.64 and 2.56 a second); whether 0 means still or unclassified is open |
| 69–70 | i16 | temperature channel 1, °C × 10 |
| 71–72 | i16 | temperature channel 2, °C × 10 |
| 73–74 | 2 | skin temperature, °C × 100 |
| 75–76 | 2 | optical drive or fit level, u16, steps of 16 (see below) |
| 79 | 1 | SpO2 burst marker: one value inside a burst, 6 otherwise; the value differs by strap |
| 81 | 1 | the strap's own sleep state: bits 4–5 stage, bits 2–3 sustained walk, bits 0–1 movement (see below) |
| 82 | 1 | SpO2, percent (70–100); 0 = no measurement, other values are status codes (see below) |

**R-R unit.** Milliseconds, proven three ways on 50.44 captures: over 517 one-minute windows where every
beat is present the intervals add up to 1000.1 per second (median; milliseconds predict 1000, 1/1024 s
units predict 1024); 99.9% of 3,402 R-R values seen on the standard `2A37` signal appear word for word
in the stored record 2–3 s later; and the standard signal's intervals average 1.004 × 60000/bpm.

**Step counter (57–58).** A running step count that goes up while walking and **resets to 0** now and
then: 33 times across our 56,693 captured records, most often in the second the heart rate drops to 0 as
the strap comes off. A second strap showed the same after being taken off and put back on (issue #6). Add
up the rises; never subtract first from last. In a timed indoor walk (16 Dec 2026, about 2 min 20 s) it stayed flat while standing, rose
1.6–1.8 per second while walking (a normal walking cadence), and offset 63 read 1 (walk) for exactly those
seconds. Against a hand count it rose by 198 over about 200 counted steps (within about 1%), stayed flat
through 20 s of standing, then climbed again on stairs. NOOP reads it the same way.

**Skin temperature (73–74).** °C × 100, no offset: on a second strap the median over each night's
`asleep` records matched the strap maker's app's nightly skin temperature within about 0.06 °C on average
over 10 nights (issue #6).

**SpO2 (82).** Measured only while the strap's sleep state is `asleep`, in bursts of 30 consecutive
records every 20 minutes. The first burst starts 19.6 minutes after the state turns `asleep` (both latches
on our Dec 15 night; 8 of 10 nights on a second strap), so a 20-minute timer seems to start at the latch.
No awake record has carried a value on either strap. Inside a burst, values outside 70–100 are status
codes, not percentages (2, 4, 8, 16, 32, 128, 136, 144, 160, 168 …; 86 of our 360 burst bytes), sometimes
for a whole burst. The mean of the 70–100 values in the sleep window matched the strap maker's nightly SpO2
figure to 0.09 points on average over 10 nights on the second strap. Offset 79 marks the burst records:
178 on our strap (360 of 360, both ways), 98 on the second; 6 otherwise on both.

**Offset 75–76.** A u16 in steps of 16 (every one of our records) that follows how the strap sits, not
sleep: on a second strap 1,888–2,400 on the wrist, 1,104 on a bicep band, 848 with the band tightened and
1,248 loosened (issue #6). Our asleep records hold 1,888 or 1,616. It looks like an optical drive or fit
level; Gosling keeps it raw. The value 3072 is different: it shows up on the one or two records written
when the strap starts storing again after a pause, and those records repeat the heart rate from before
the pause. On a second strap that happens on every re-wear, followed by about 11 s with no records
(issue #7). Ours also writes it after pauses with no heart rate on either side, and not after every
pause (13 of 56 gaps of 10 s or more), so treat it as "storage resumed, stale copy" and skip those records.

**Sleep state (81).** Bits 4–5 are the strap's sleep stage. The low nibble was first read as on-wrist
(bits 0–1) and wake quality (bits 2–3); both readings were wrong (issue #7, checked on our 56,693
records). Bits 2–3 are a sustained-walking level: never set outside `awake`, and offset 63 reads walk on
95% of the seconds where they read 3. Bit 0 follows movement: set seconds are walking 22% of the time
against 4%, and it is set on 31% of awake records but 3% of asleep ones. Bit 1 has never been seen set.

### Revision 26: one second of optical waveform

| Offset | Size | Field |
|---|---|---|
| 11–14 | 4 | record index |
| 15–18 | 4 | unix seconds |
| 19–20 | 2 | sub-second stamp, equal to revision 18's in 1,461 of 1,461 paired records |
| 21–22 | 2 | burst index |
| 23–26 | i32 | optical base code (absolute ADC value, signed: 30 of 1,487 records are below zero) |
| 27–74 | 24 × i16 | waveform deltas: sample *i*+1 = base + running sum (24 Hz) |
| 75–78 | f32 | **motion**, the same value as revision 18's offset 41 |

Bytes 75–78 are identical to the revision-18 motion float of the same second in 840 of 840 paired
records. Byte 78, the float's top byte, therefore often looks like a resting heart rate (it is within
5 of the real heart rate in 558 of 840 records), but **it is not heart rate**. Gosling up to 0.3.5
exposed it as `RealtimeRecord.heartRate`. From 0.3.6 it is ``RealtimeRecord/motionIntensity`` and
`heartRate` is always nil (issue #2, reported by Noah Byrnes).

### Revisions 22, 17 and 16

See ``PublishedRecord`` and ``RawEcgRecord``: revision 22 carries a sensor blob beside
the revision-18 record of the same second, and repeats its sub-second stamp (19–20), motion (129–132) and
gravity (133–144) exactly, in 474 of 474 paired records; 17 carries 100 filtered-ECG samples (i16); 16 carries 500
raw ECG samples, 3 bytes each, 18-bit signed.

## Live streams

**Live heart rate (`0x28`)**, while TOGGLE_REALTIME_HR is on. Payload from offset 10: unix seconds (4),
sub-second stamp (2, in 32,768ths of a second), heart rate (1), R-R count (1), then R-R intervals in milliseconds (2 each).

**Live steps (`0x29`)**, firmware 50.44 and later, while TOGGLE_REALTIME_STEPS is on: one 36-byte packet
a second. Packet counter at 10–13, unix seconds at 14–17, sub-second stamp at 18–19, step count at 20–21, status at 22. By other
people's reports the stream switches itself off after about 12 hours; we have not measured that.

**Raw sensor records (`0x2B`)**, while the raw stream is armed. Byte 9 is the revision. Our straps send
revision 21: 1244-byte frames holding one second of motion at 100 Hz:

| Inner offset (frame − 8) | Field |
|---|---|
| 14–19 | block A header: capacity 100 (u16), sample count (u16), sensor id `3` (accelerometer), flags `0` |
| 20–619 | accelerometer x, y, z: 3 × 100 i16, 4096 counts per g |
| 620–625 | block B header: capacity 100, sample count, sensor id `5` (gyroscope), flags `2` |
| 632–1231 | gyroscope x, y, z: 3 × 100 i16, 2000/32768 °/s per count, same axes as the accelerometer |

The sensor ids (3 and 5) and flags (0 and 2) are the same in all 216 captured records. The gyroscope's
axes and scale are checked against gravity on two captures: turning the first still reading by the integrated
gyroscope lands within about 2° of the next one (details in UNKNOWNS.md).
Some MG captures from other people carry a different revision (17, an ECG record); Gosling exposes the
revision and decodes only what has been verified for it. The revision-17 heart-rate, variability and
sample fields are read only on revision 17: on revision 21 the same offsets fall inside the accelerometer
arrays, and reading them gave a "heart rate" of 209 against a real 69 (issue #1, reported by Noah Byrnes).
On our own 216 live revision-21 records that byte runs from 0 to 252. In 1,384 stored ones it equals the
heart rate of the same second once.

## The standard services

**Heart Rate Measurement (`2A37`)** follows the Bluetooth spec's layout: a flags byte (bit 0: 16-bit
heart rate; bit 3: energy expended present; bit 4: R-R present), the heart rate, then optional energy
and R-R values. The strap sets only bit 4, and only on notifications that carry beats (3,509 of 5,323
captured notifications).

One departure from the spec: **the R-R values are milliseconds**, not the spec's 1/1024 s (see the
revision-18 evidence above: the same words as the stored record). A generic spec-following parser
reports them 2.3% short on this strap.

## Link behaviour

- **Reconnect cooldown: 30 seconds after a fast drop.** Reconnecting 2–10 s after a link that dropped
  soon after connecting gives a link that accepts writes and answers nothing; 30–60 s always works. A
  link that had been up longer reconnects at once (Gosling leaves the connect pending, which also
  survives the app being suspended).
- **Restored links.** After iOS restores a connection, its subscriptions can report "notifying" and
  deliver nothing. Turning each one off and on again fixes it.
- **Write refusals.** The strap occasionally refuses a write-with-response although the link is fine;
  Gosling retries that one write once without response. Accepted writes are never repeated.
- **One hello per link.** Sending the hello or the clock again in the middle of a history sync stops
  the strap's data flow (found by NOOP; Gosling sends each once per link).

## What Gosling deliberately never sends

Nothing that can erase, reflash, reboot or otherwise permanently change a strap: no firmware update, no
flash erase or trim beyond the history ack, no ship mode, no reboot, no factory reset. None of those
commands is reachable from the public API; `PublicSurfaceTests` fails if one appears.

The **config verbs** stay out of the API for the same reason. `SET_FF_VALUE` `0x78` carries `01`, a flag name
in ASCII NUL-padded to 32 bytes, an ASCII-digit value and 7 zeros; `GET_FF_VALUE` `0x80` reads a flag back.
Reported by app610 (issue #8) and confirmed in one research session of ours, where every write read back as
sent. `SET_DEVICE_CONFIG` `0x77` (`01`, a key padded to 32 bytes, one value byte) is app610's report only.
The values persist on the strap, and an ACK does not prove what was stored, so a client that writes one has
to read it back. Gosling never writes them.
