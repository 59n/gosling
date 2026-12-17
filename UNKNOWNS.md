# What Gosling does not know

An honest harness documents where the wire has not been pinned yet. This
file is that list. Every entry says what is unknown, what we have instead,
and what would settle it. Everything here comes from captured frames on one
strap, firmware 50.44.1.0.

## The sensor streams

- **The real-time record's leftovers.** `RealtimeRecord` (PPG base code +
  24 AC-coupled deltas + HR byte) is decoded and attested by capture
  statistics. *Remaining:* the per-burst u16
  pair at @19-20 (constant within a burst, different between bursts) and
  the four raw bytes @75/@79/@81/@82.
- **The rev-21 raw record's accelerometer.** Settled for the accelerometer:
  on this strap `armRawStream()` delivers revision-21 records (not the
  revision-17 layout other clients describe), 1232 bytes: a 20-byte header,
  three i16-LE accelerometer arrays of 100 samples at record offsets 20,
  220 and 420, 12 bytes of metadata at 620 (100, 99, 517, 0, 0, 0), then
  three gyroscope arrays from 632. Accelerometer counts are 4096 per g
  (the ICM-45686's ±8 g range), and the three arrays are x, y, z in the
  same order and sign as `HistoricalRecord.gravity`: over 216 seconds of a
  worn strap (2026-12-15), each record's mean / 4096 matched the stored
  gravity of the same strap second with an RMS error of 0.0007 g (max
  0.009 g); every other axis order or sign was 0.44 g or worse, and one
  second off was 0.19 g. So the stored gravity is the per-second mean of
  this stream. Claim by noah (@allen3clix), checked here on our own
  captures. *Remaining:* the gyroscope's axis order and unit, the two
  sample counts in the metadata (100 and 99 here), and the third field
  (517). *Settled by:* a capture with a known rotation.
- **When the raw stream flows.** Of the arm writes, write 106 is the
  one the stream depends on (ten bisection runs: every run carrying it
  streamed, every run without it was silent). The stream also needs the
  strap awake: right after a long idle gap, full arms stayed silent until
  the strap woke. The stream stops on its own after the requested
  duration. *Remaining:* what exactly "awake" means (wear, motion, a
  window).
- **Recording while disconnected.** Settled: during a 48-minute wear with
  the link off, the next drain brought every second back at a steady
  1 record/s. One 7.7-minute gap matched a shower: recording pauses in
  water, as it does off-wrist.
- **The status-word block @75..80.** Pinned: @79 marks exactly the records
  inside an SpO2 burst (178 here, 360/360 both ways; 98 on a second strap,
  issue #6; 6 otherwise on both), with @78/@80 flipping in the same
  records. @75..76 is a u16 in steps of 16 that follows how the strap sits
  (wrist, bicep band, band tension; issue #6), so the asleep-only (96, 7)
  pair seen here is a typical wrist value, not a sleep marker.
  *Remaining:* the exact meaning of @75 (drive current or a fit level) and
  of @77..80, and why the @79 marker differs between straps.
- **The sleep state's low nibble (@81 bits 0..3).** Pinned (issue #7,
  checked on our records): bits 2..3 are a sustained-walking level, bit 0
  follows movement, bit 1 is never set. *Remaining:* what separates walk
  levels 1, 2 and 3 (ours mostly 3, a second strap mostly 2), and whether
  bit 0 is motion or arousal. Also open: why @75 = 3072 (the stale records
  after a storage pause) follows only some pauses (13 of 56 here).
- **The undecoded tails.** These stay raw on purpose: the historical head
  flags (@19..21), the cardiac/status block (@33..40), the status words
  (@75..80), the unknown words (@59..62; @57 is the step counter, which
  resets to 0), and the trailing float (@113..116: on an
  overnight wear it runs -5.29..-1.89 and climbs with HR, corr 0.62, about
  0.02 per BPM; weaker with motion, corr 0.33; not a temperature).
- **The SpO2 status codes.** `HistoricalRecord.sleepSpO2` is settled:
  bursts of exactly 30 records every 20 minutes, the first 19.6 minutes
  after the sleep state turns asleep, never while awake (two straps,
  issue #6). Values outside 70...100 are status codes. *Remaining:* what
  each code means (they look like bit flags: 2, 4, 8, 16, 32, 128 ...).
- **The revision-22 blob.** Marker 0x16 records have golden bytes and a
  pinned head; the blob's stable fields are pinned (see
  `PublishedRecord`). *Remaining:* the varying fields (a u32 counter, a
  24-sample block, status bytes), which stay raw.
- **The motion unit.** `motionIntensity` reads below 0.05 on every still
  record and spikes through arm swings, so it is acceleration-like.
  *Remaining:* its unit. *Settled by:* a capture with a known motion
  profile.
- **ECG.** Raw-ECG (marker 0x10) and filtered-ECG (marker 0x11) shapes are
  decoded from a finger-on capture, but its contact was weak: no beats, so
  the filtered samples are all zero. *Settled by:* a capture with good
  contact.

## The event codes

- **Battery pack (0x6d).** Layout reported from a strap with a pack
  (issue #6), see the protocol reference. *Remaining:* the two bytes at
  @45..46, and a capture with a pack on our own strap.

- **Named codes.** 0x01 error, 0x03 battery level (state of charge x10,
  millivolts, charge bit), 0x09 / 0x0a on-body
  / off-body, 0x0b / 0x0c connected / disconnected, 0x1d a 10-minute
  data-collection tick, 0x6e charge status snapshot. The wire frame's
  offsets 16-17 are a running counter and 18-19 the body length.
- *Remaining:* codes that have not fired in a capture yet stay opaque, as
  in other clients.

## The protocol's edges

- **Locked straps.** A LOCKED strap answers the hello and refuses history
  and live streams. What else it accepts has not been tested.
- **WHOOP 4.0.** Out of scope on purpose: a different protocol, covered by other
  clients.

## What the harness will never claim

- It is **a** documented protocol, not **the** protocol. One strap, one
  firmware (50.44.1.0), dozens of sessions. The sample is what it is, and
  the docs say so.
