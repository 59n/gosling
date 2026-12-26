# What Gosling does not know

An honest harness documents where the wire has not been pinned yet. This
file is that list. Every entry says what is unknown, what we have instead,
and what would settle it. Everything here comes from captured frames on our
own straps (a 5.0 and an MG, nearly all of it on firmware 50.44.1.0), except for items marked as reported from
elsewhere. Those from issue #8 (app610) rest on two sources: app610's own
MG (50.44.1.0) and digitalerdude's public WHOOP 5.0 capture (NOOP issue
#103, firmware unknown). Each entry says whether we could check the claim
on our own captures.

## The sensor streams

- **The real-time record's leftovers.** `RealtimeRecord` (PPG base code +
  24 AC-coupled deltas + the motion float at @75-78, identical to the
  historical record's @41 in 840 of 840 paired records) is decoded and
  attested by capture statistics. Byte 78 is not heart rate (issue #2),
  and @19-20 is the sub-second stamp, not burst state (1,461 of 1,461
  paired records).
  *Remaining:* the three raw bytes @79/@81/@82.
- **The rev-21 raw record.** Settled, kept here for the evidence:
  on this strap `armRawStream()` delivers revision-21 records (not the
  revision-17 layout other clients describe), 1232 bytes: a 20-byte header,
  three i16-LE accelerometer arrays of 100 samples at record offsets 20,
  220 and 420, 12 bytes of metadata at 620, then three gyroscope arrays
  from 632. Accelerometer counts are 4096 per g
  (the ICM-45686's ±8 g range), and the three arrays are x, y, z in the
  same order and sign as `HistoricalRecord.gravity`: over 216 seconds of a
  worn strap (2026-12-15), each record's mean / 4096 matched the stored
  gravity of the same strap second with an RMS error of 0.0007 g (max
  0.009 g); every other axis order or sign was 0.44 g or worse, and one
  second off was 0.19 g. So the stored gravity is the per-second mean of
  this stream. Claim by noah (@allen3clix), checked here on our own
  captures. The metadata is settled too (see `Protocol.md`; issue #8
  agrees): capacity u16 (always 100), sample count u16, then sensor id 3
  (accelerometer) or 5 (gyroscope) with flags 0 or 2; id 5 and flags 2 are
  the bytes that read 517. The two counts are independent. The gyroscope's
  was 100 in 211 of our 216 live records, 99 in 4 and 0 in 1; in our 1,385
  stored ones, 100 in 1,380, 99 in 2 and 0 in 3. When it is 0 the gyroscope
  arrays are all zero.
  The gyroscope arrays are x, y, z too, same axes as the accelerometer,
  positive counts turning counterclockwise about the axis (right-hand
  rule), 2000 / 32768 °/s per count (±2000 °/s). Checked against gravity:
  between two still moments, integrating the gyroscope has to turn the
  first gravity reading into the second. Over 35 turns of 8° to 118° in
  one capture (2026-12-14) the median error is 1.7°, and over 5 turns in
  another (2026-12-15) 2.2°. The best-fitting scale is 0.060 °/s per count
  in both, against 0.061 for ±2000 °/s; ±1000 and ±4000 miss by 10° or
  more. In the larger capture the next best axis order or sign misses by
  7.2°. app610 found the same axes and signs on another strap (issue #8,
  322 records). A small offset at rest (12 counts on x here) should be removed
  before integrating for long.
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
- **The head byte @21.** The u16 before it (@19..20) is settled: the
  sub-second part of the timestamp, see `HistoricalRecord.subsecond`. @21
  itself is 0 in all 56,745 of our stored records and in all 18,602 of
  digitalerdude's public capture.
- **Bytes @10 and @32 of the historical record.** @10 is 128, 130 or 0
  (48,291, 8,089 and 347 of 56,727 records); @32 is 0 in 90% of them and
  mostly 128 otherwise. Exposed raw as `unknownByte10` and `unknownByte32`.
  *Remaining:* what they mean.
- **The undecoded tails.** These stay raw on purpose: the historical head
  byte (@21, above), the cardiac/status block (@33..40), the status words
  (@75..80), the unknown words (@59..62; @57 is the step counter, which
  resets to 0), and the trailing float (@113..116: on an
  overnight wear it runs -5.29..-1.89 and climbs with HR, corr 0.62, about
  0.02 per BPM; weaker with motion, corr 0.33; not a temperature).
  Also open: bits 4 and 7 of the flags byte @36. Neither is a heart-rate
  or R-R validity flag. Bit 7 is set in ~96% of digitalerdude's public 5.0
  capture and never on our strap or app610's MG (both 50.44.1.0). Bit 4 is
  set in ~2% of app610's records and never in ours or the public capture.
  There it comes in unbroken runs of 11 to 541 seconds, always together
  with bits 3 and 5, while @108/@109 read low; app610's guess is a weak
  optical signal still settling. *Settled by:* captures that set them, with
  a known model and firmware.
- **The SpO2 status codes.** `HistoricalRecord.sleepSpO2` is settled:
  bursts of exactly 30 records every 20 minutes, the first 19.6 minutes
  after the sleep state turns asleep, never while awake (two straps,
  issue #6). Values outside 70...100 are status codes. *Remaining:* what
  each code means (they look like bit flags: 2, 4, 8, 16, 32, 128 ...).
- **The revision-22 blob.** Marker 0x16 records have golden bytes and a
  pinned head; so are its motion and gravity, which repeat the
  historical record's of the same second (474 of 474). *Remaining:* the u32
  at @0x17, the 24-sample block after it and the status bytes, which stay
  raw.
- **The motion unit.** `motionIntensity` reads below 0.05 on every still
  record and spikes through arm swings, so it is acceleration-like.
  *Remaining:* its unit. *Settled by:* a capture with a known motion
  profile.
- **ECG.** Raw-ECG (marker 0x10) and filtered-ECG (marker 0x11) shapes are
  decoded from a finger-on capture, but its contact was weak: no beats, so
  the filtered samples are all zero. The status block's field names now
  come from issue #8 (grade, state bits, electrode contact, verdict,
  classifier state, progress, unreadable reasons, average and live HR). We
  can't confirm them: the whole block is 0 in all 2,369 raw-ECG records we
  hold, so the classifier never ran. On app610's MG readings do finish,
  with steady contact on both electrodes: progress reaches 100 or the state
  reaches 2 in under a minute, with a verdict set. Others timed out. The R16
  tail is a count (0, 10 or 11), then 11 I and 11 Q halfwords holding that
  many entries, little-endian (neighbouring entries differ by 5 on average
  that way, by 1,975 the other way). *Remaining:* what the I and Q stream
  measures, and the status bytes of a reading that finishes.
  *Settled by:* a capture with good contact.
- **The R20 optical record (marker 0x14).** Layout reported by app610
  (issue #8) and checked on 1,385 records of ours: 2,140 bytes, a 26-byte
  header, five 422-byte blocks at frame 26, 448, 870, 1292 and 1714, CRC at
  2136. Each block is a 21-byte head, slot A (50 × i32), slot B (50 × i32)
  and one zero byte. The head as reported:

  | Offset in block | Type | Field |
  |---|---|---|
  | 0 | u8 | samples per slot, 0-50 |
  | 1 / 4 | u8 | LED select A / B |
  | 2 / 5 | u16 | LED drive step A / B |
  | 7 / 14 | u8 | detector select A / B |
  | 8 / 15 | u32 | range A / B (16 or 32) |
  | 12 / 19 | i16 | offset A / B (0, 800, 1600, 2400) |

  Confirmed on ours: the sample counts are [25, 0, 0, 25, 25] in every
  record and match the filled samples, header @23 is 25 (samples per second)
  with @10 = 0x81, block 0's drive B is always twice A, block 3's drive is
  zero, and the ranges and offsets take only the values above. app610 also
  sees 50 per second with @10 = 0x01.

  What each block carries, from app610's MG:

  | Block | Strap channel | Light | Fills by itself |
  |---|---|---|---|
  | 0 | 1 | green | always |
  | 1 | 2 | red | only in ~30 s bursts during sleep |
  | 2 | 4 | infrared | only in ~30 s bursts during sleep |
  | 3 | 3 | none (dark reference) | always |
  | 4 | 6 | low drive, not identified | always |

  Slots A and B are the same light on two detectors. app610 matched blocks
  to channels by reading the strap's channel settings. Our 1,385 records
  agree in every one: LED select, detectors and range are what app610 lists
  for that channel. Drive looks like the setting divided by 10, but moves by
  itself (red is 12750 in 1,381 records and 5300 in 4, the same two values
  app610 saw).
  The names red and infrared are app610's reading of the data, not
  something the strap says. Over one night's 8 bursts their slot B
  red/infrared ratio moved opposite to the SpO2 byte @82 (r = -0.96).

  Red and infrared can also be switched on while awake (app610, one strap,
  one person, about 10 s per channel, one at a time). Both showed a pulse
  that follows green (correlation 0.95 to 0.96 for red, 0.73 and 0.97 for
  infrared), and heart rate kept arriving. Command 61 writes a channel
  setting and 62 reads it: three u32 LE, channel, setting, value. Setting 13
  is the channel's on/off switch. That format and setting 13 come from the
  public NOOP protocol docs. Before it, app610 starts live R20 with 107
  (ENABLE_OPTICAL_DATA) `01 01`, 81 (START_RAW_DATA) `02`, a u32 LE timeout
  in ms and `00 00 00`, then 108 `01 01`. To stop: 82 `01`, then 107
  `01 00`. It uses a lot of the strap's storage and more battery. We have
  not tried any of it and Gosling sends none of it: 62 returns the stored
  setting rather than what is running, the strap changes drive by itself,
  and nobody has checked whether setting 13 survives a disconnect.
  **Warning:** app610 has since reported a side effect after a test like
  this: the strap stayed in an odd state until it was restarted (details to
  follow on issue #8). Until that is understood, treat command 61 as unsafe.
  None of our records were taken asleep, and what had switched ours on is
  unknown: nothing in that capture did.
  *Remaining:* red and infrared at the same time, whether their ratio gives
  SpO2, what block 4 is, and what the reported side effect is.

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

- **Config verbs (documented, not exposed).** From issue #8 (app610):
  `SET_FF_VALUE` 0x78 (`01`, a flag name ASCII NUL-padded to 32, an
  ASCII-digit value, 7 zeros), `GET_FF_VALUE` 0x80 to read a flag back, and
  `SET_DEVICE_CONFIG` 0x77 (`01`, a key padded to 32, one value byte). The
  first two match one research session of ours, where every write read back
  as sent; 0x77 we have never captured. app610 also reports that the
  official client writes 16 flags after the hello, and that the device
  setting `whoop_live_hr_in_adv_ind_pkt` makes the strap advertise standard
  HR. Values persist on the strap and an ACK does not prove what was
  stored, so read back after every write. Gosling wraps none of them.
  For `enable_r22_packets`, '1' permits revision 22 and '2' does not: our
  strap sent none at '2' (6,797 records) and one a second at '1', and the
  NOOP protocol docs say the same, although the official client writes '2'.
  *Remaining:* what the other values mean. app610 confirmed '0' = off for
  device settings only.
- **Locked straps.** A LOCKED strap answers the hello and refuses history
  and live streams. What else it accepts has not been tested.
- **WHOOP 4.0.** Out of scope on purpose: a different protocol, covered by other
  clients.

## What the harness will never claim

- It is **a** documented protocol, not **the** protocol. Two straps, two
  firmware versions, dozens of sessions. The sample is what it is, and
  the docs say so.
