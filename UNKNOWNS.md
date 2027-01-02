# What Gosling does not know

An honest harness documents where the wire has not been pinned yet. This
file is that list. Every entry says what is unknown, what we have instead,
and what would settle it. Everything here comes from captured frames on our
own straps (a 5.0 and two MGs, nearly all of it on firmware 50.44.1.0), except for items marked as reported from
elsewhere. Those from issue #8 (app610) rest on two sources: app610's own
MG (50.44.1.0) and digitalerdude's public WHOOP 5.0 capture (NOOP issue
#103, firmware unknown). Each entry says whether we could check the claim
on our own captures. Entries marked **Settled** are kept for the evidence
behind them; in the others, *Remaining* is what is still open.

## The sensor streams

- **The real-time record's leftovers.** `RealtimeRecord` (PPG base code +
  24 AC-coupled deltas + the motion float at @75-78, identical to the
  historical record's @41 in 840 of 840 paired records) is decoded and
  attested by capture statistics. Byte 78 is not heart rate (issue #2),
  and @19-20 is the sub-second stamp, not burst state (1,461 of 1,461
  paired records).
  *Remaining:* the raw bytes @10 and @79..83. @80 is non-zero in real
  captures. One lead: @79..80 read as one u16 LE may be the light setting,
  the historical record's @75. In the two real records kept with the tests it
  is a multiple of 16 within the range seen for the light setting. That is no
  proof: neither has the historical record of its second beside it. All are exposed: @10, @80 and @83 as `unknownByte10`,
  `unknownByte80` and `unknownByte83`, the other three in `undecodedTail`.
  *Settled by:* pairing them with the historical record of the same second;
  for the lead, @79..80 equal to @75 in every pair while the setting changes.
- **The rev-21 raw record.** **Settled**, kept here for the evidence:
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
- **Recording while disconnected.** **Settled:** during a 48-minute wear with
  the link off, the next drain brought every second back at a steady
  1 record/s. One 7.7-minute gap matched a shower: recording pauses in
  water, as it does off-wrist.
- **The status-word block @75..80.** **Settled** in part: @79
  (`HistoricalRecord.spo2BurstMarker`) marks exactly the records
  inside an SpO2 burst (178 here, 360/360 both ways; 98 on a second strap,
  issue #6; 6 otherwise on both), with @78/@80 flipping in the same
  records. On an MG (2026-12-30) the three bytes @78..80 were 12, 6, 12
  outside a burst and first 7, 2, 7, later 11, 98, 6 inside one, changing in
  the middle of a burst. So the value is not fixed per strap. Bit 2 of @79
  is clear in every burst value seen (178, 98, 2) and set in the 6 outside
  one, except in a single MG record outside a burst (1 of 31,438), written
  just after its sleep state went back to awake.
  @75..76 is a u16 in steps of 16 that follows how the strap sits
  (wrist, bicep band, band tension; issue #6), so the asleep-only (96, 7)
  pair seen here is a typical wrist value, not a sleep marker.
  @75 (`HistoricalRecord.lightSetting`) is the light setting the strap has picked, not the tightness itself.
  On an MG (2026-12-29) each value went with one green drive and one offset
  in the revision-20 record of the same second (513 of 513, three settings,
  see `Protocol.md`). In one test it moved with the fit (2640 normal, 2272
  loose, 2912 tight); in a second, taken during ECG sessions, it stayed 2400
  loose, tight and normal. So it changes when the strap recalibrates. The
  top bits were set only around such a change: 0x4000 for 9 s, 0x8000 for
  8 s, and 0x2000 around taking the strap off, one time each. Revision 22
  repeats the value for the same second (466 of 466, see its entry). Several
  values seen there look like 1968 or 1632 with top bits added: 6064 is 1968 +
  0x1000, 10160 is 1968 + 0x2000, 42928 is 1968 + 0xA000 and 9824 is 1632 +
  0x2000. So bit 12 may be a flag as well.
  *Remaining:* how the number encodes drive and offset, which top bits are
  flags, what makes the strap
  recalibrate, why @75 = 3072 (the stale records after a storage pause)
  follows only some pauses (13 of 56 here), the meaning of @77..80, and what changes the @79 marker
  between bursts, straps and even inside one burst.
- **The sleep state's low nibble (@81 bits 0..3).** **Settled** in part (issue #7,
  checked on our records): bits 2..3 are a sustained-walking level, bit 0
  follows movement, bit 1 is never set. *Remaining:* what separates walk
  levels 1, 2 and 3 (ours mostly 3, a second strap mostly 2), and whether
  bit 0 is motion or arousal.
- **The head byte @21.** The u16 before it (@19..20) is **settled**: the
  sub-second part of the timestamp, see `HistoricalRecord.subsecond`. @21
  itself has no known meaning (first byte of `undecodedTail`): it is 0 in all
  56,745 of our stored records and in all 18,602 of digitalerdude's public capture.
- **The step words @59..62.** @59 is **settled**: the time of one stride in
  hundredths of a second (see `HistoricalRecord.strideCentiseconds`). @61 is a
  u16 that counts steps less strictly than the step counter: over 100
  hand-counted steps on an MG (50.44.1.0) it rose by exactly 100 while the
  step counter rose by 69, and two counts take one @59 (6 windows, ratio
  0.98). It also counts arm swings. It is 0 in every record of our
  5.0 (same firmware, 3,331 steps of walking) and of our other MG (1,176
  records, 261 of them walking), so it is not a model feature.
  *Remaining:* what switches it on, and when it resets. *Settled by:* a
  longer counted walk on the strap that has it.
- **A record index that comes back.** `DataPacket.recordIndex` goes up by 1 a
  second, and every kind of record of one second shares it. In 19 of about
  15,000 historical records the same index came back 7 seconds to 80 minutes
  later, and in six cases one second carried two indexes. A corrected clock
  or a restart would explain it. *Settled by:* a capture across a clock
  change and a restart.
- **Bytes @10 and @32 of the historical record.** @10 is 128, 130 or 0
  (48,291, 8,089 and 347 of 56,727 records); @32 is 0 in 90% of them and
  mostly 128 otherwise. Exposed raw as `unknownByte10` and `unknownByte32`.
  What the 0 in @10 means is **settled**: the strap is running an ECG
  measurement, or did so in the last 20 s or so. Over all captures on two MGs
  862 records have it, 856 of them with a raw ECG record in the same second
  whose lead-off count is 10 or 11. An earlier note here said it marks stored
  raw records. That was wrong: 2,027 other seconds have a raw ECG record and
  read 128 (all but 4 with a count of 0, so idle), and 1,382 seconds with only
  raw optical or motion records read 128 too. @32 has bit 6 set only
  with a loose strap (36 of 50 seconds, 0 in 598 others of the same test),
  in as many seconds as bit 6 of the flags byte @36.
  *Remaining:* 128 against 130 in @10, and the other bits of @32.
- **The undecoded tails.** These stay raw on purpose: the cardiac/status block (@33..40), the status
  words @77..78 and @80, and the trailing float (@113..116: on an
  overnight wear it runs -5.29..-1.89 and climbs with HR, corr 0.62, about
  0.02 per BPM; weaker with motion, corr 0.33; not a temperature).
  Also open: bits 4 and 7 of the flags byte @36 (`unknownByte36`). Neither is a heart-rate
  or R-R validity flag. Bit 7 is set in ~96% of digitalerdude's public 5.0
  capture and never on our strap or app610's MG (both 50.44.1.0). Bit 4 is
  set in ~2% of app610's records and never in ours or the public capture.
  There it comes in unbroken runs of 11 to 541 seconds, always together
  with bits 3 and 5, while @108/@109 read low; app610's guess is a weak
  optical signal still settling. *Settled by:* captures that set them, with
  a known model and firmware.
- **The SpO2 status codes.** `HistoricalRecord.sleepSpO2` is **settled**:
  bursts of exactly 30 records every 20 minutes, the first 19.6 minutes
  after the sleep state turns asleep, never in a record the strap calls
  awake (two straps, issue #6, and one night on an MG). Values outside 70...100 are status codes. *Remaining:* what
  each code means. They look like bit flags that combine (168 = 128 + 32 +
  8). In our first night with codes (86 bytes in 12 bursts), 64 never appears,
  and every percentage directly next to a 2 is exactly 100 (12 of 12), so 2
  may mean a result above 100 that was capped. 8 appears in a single burst,
  one with movement and a raised heart rate.
  A night on an MG (2026-12-30, 116 codes in 18 bursts) fits that in part.
  Codes with 8 came mostly with movement or a fast-changing heart rate (over
  the 30 s before, a median spread of 23 bpm against 6 for percentages), but
  one run of 15 was fairly still. Codes with 16 came mostly with stronger
  movement, often with no optical amplitude measured (@108/@109 = 128). 32
  and 128 also came alone at rest, often right before or after good
  percentages. 4 came alone, five seconds in a row, once. 2 never came, so
  the idea about 100 is untested there. One 88 between codes can be a
  percentage or 64 + 16 + 8. *Settled by:* more nights.
- **Sleep stage 3.** Gosling calls it `up`, but on an MG (2026-12-30) it came
  twice, for 18 and 14 minutes, while the wearer was in bed and possibly
  awake for part of it: no steps, and almost no motion in the second one.
  After each the SpO2 timer started again. *Settled by:* a night with noted
  times of lying awake and of getting up.
- **The revision-22 blob.** Marker 0x16 records have golden bytes and a
  pinned head; so are its motion and gravity, which repeat the
  historical record's of the same second (474 of 474).
  **Settled:** the u16 at @0x91 is the light setting, the historical record's
  @75: equal in 466 of 466 paired records (308 and 158, two captures,
  2026-12-15), with 1968, 1792, 1632, 3072, 6064, 9824, 10160 and 42928 as
  values. The older "176 in 297 frames" was one byte misread: 1968 is 0x07B0,
  and 0xB0 is 176. *Remaining:* the u16 after it at @0x93 (0 in 448 records,
  12 in 19), the u32 at @0x17, the 24-sample block after that and the status
  bytes, which stay raw. *Settled by:* pairing them with the other records of
  the same second.
- **The motion unit.** `motionIntensity` follows jerk: how much the
  acceleration changes from sample to sample. Against the raw 100 Hz
  accelerometer of the same second (493 s on an MG, still to hard shaking)
  the RMS difference between samples 20 ms apart correlates at 0.96, and the
  spread of the acceleration only at 0.62. The value is about 1.1 to 1.3
  times that difference in g, but the ratio wanders by half, so the formula
  is not exact. *Remaining:* the exact formula, probably on filtered or
  faster samples. *Settled by:* a formula that matches second by second.
- **ECG.** The sample rates are **settled**. Raw ECG (marker 0x10) is 500 a
  second: full records hold 500 samples and step by one second, and 50 Hz
  mains hum in them reads 49.98 to 50.02 Hz. Filtered ECG (marker 0x11) is
  100 a second, from a live 75-second reading on an MG (2026-12-29, 76
  records, no gaps). In that reading progress, classifier state, average HR
  and live HR behave as issue #8 names them, and @29..30 is the RMSSD of the
  last 30 seconds of beats (three values, each within about 1 ms). An
  earlier note here said our stored captures hold no beats. That was wrong:
  the raw records do (60.9 and 58.2 bpm, against 57 to 61 and 59 to 60 from
  the optical sensor). One filtered count is about 16 raw counts (15.7 to
  15.9 between 2 and 20 Hz, over about 50 s of the same heartbeats), so one known
  signal settles both scales. The status block is 0 in the 2,369 raw-ECG
  records of our first captures and filled in the 225 stored from readings
  started with `ecgStartPlan`. The tail is a count (0, 10 or 11), then 11 I and 11 Q
  halfwords holding that many entries, little-endian (neighbouring entries
  differ by 5 on average that way, by 1,975 the other way).
  The I and Q values follow electrode contact, so they are most likely the
  lead-off impedance measurement: about (52, -29) with a hand on the
  electrodes, (360, 250) within a second of letting go, and back on contact,
  together with the contact bit, about 10 pairs a second.
  Each 3-byte raw sample has 6 bits above its 18-bit value. In the Dec 15
  finger capture they are non-zero in 486 of 490 filled samples, in three
  patterns (100000 in 306, 110000 in 176, 010000 in 4), and zero in all
  padding. `RawEcgRecord.rawFrame` has them.
  *Remaining:* what those 6 bits mean; the scale in millivolts; why the filtered records stored on
  Dec 15 are all zero while the raw ones hold beats (a reading started with
  `ecgStartPlan` stores no filtered records at all); the unit of I and Q;
  the verdict and unreadable codes other than the one value seen (three
  readings spoiled on purpose for 40 s each never reached a verdict).
  *Settled by:* for the scale, a known signal (an ECG simulator's 1 mV
  pulse); for the rest, more readings.
- **The R20 optical record (marker 0x14).** Layout reported by app610
  (issue #8) and checked on 1,385 records of ours, all at 25 samples a
  second (225 later ones, mostly at 50, are below): 2,140 bytes, a 26-byte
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

  Confirmed on those 1,385: the sample counts are [25, 0, 0, 25, 25] in every
  record and match the filled samples, header @23 is 25 (samples per second)
  with @10 = 0x81, block 0's drive B is always twice A, block 3's drive is
  zero, and the ranges and offsets take only the values above. app610 also
  sees 50 per second with @10 = 0x01, and 222 of our own later records hold 50
  per second.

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
  **Warning: treat command 61 as unsafe.** After the red and infrared test
  app610's MG (50.44.1.0) misbehaved until it was restarted (issue #8,
  2026-12-27). The green LED stayed on, also off the wrist, and switching 82,
  107 and 108 off was accepted but did not clear it. The next night had no
  valid SpO2 value at @82, and the strap's log showed optical settings other
  than the requested ones. After the restart the SpO2 bursts were back: the
  first about 1,172 s after the strap flagged sleep, then every 1,200 s, about
  30 s each, which is the rhythm we measured too (19.6 and 20 minutes).
  app610 restarted it with command 29 (REBOOT_STRAP) and an empty payload
  (issue #8, 2026-12-31): the strap drops the link, comes back by itself and
  keeps its stored history. Whether an empty battery clears it too is not
  known, and we have not checked ourselves that the history stays. Gosling does
  not send 29. It is not proven that 61 was the cause. app610's limits: one strap, burst times
  taken from log lines, and a log of only the last part of the bad night.
  None of our records were taken asleep: a whole night on an MG
  (2026-12-30), with nothing switched on, stored no revision 20 or 21 at all.
  What switched the first 1,385 on is
  unknown, but one switch is now known: raw save (125) during an ECG session
  stores revision 20 and 21 beside the raw ECG, one each a second (225 of
  each, 2026-12-29). There the filled blocks are the same three, at 50
  samples a second in 222 records and 25 in 3, with the red and infrared
  blocks empty.
  *Remaining:* red and infrared at the same time, whether their ratio gives
  SpO2, what block 4 is, and whether command 61
  caused the side effect.

- **Bytes that have always been zero.** @64..68 of the historical record (0 in
  all 56,727 records checked) and @0xea..0xeb of the filtered-ECG record have no
  field. They are in `rawFrame`, like every other byte of a stored record.
  *Settled by:* a record where they are not zero.

## The event codes

- **Battery pack (0x6d).** Layout reported in issue #6 and checked on an MG
  with three packs (2026-12-29), see the protocol reference. Bytes @45..46
  are `01 0c` for all three, on the strap, on USB power and after a swap, so
  they are not a charging state and not the pack's identity; a hardware or
  firmware version would fit. *Settled by:* a pack that reads differently.

- **Named codes.** 0x01 error, 0x03 battery level (state of charge x10,
  millivolts, charge bit), 0x09 / 0x0a on-body
  / off-body, 0x0b / 0x0c connected / disconnected, 0x1d a 10-minute
  data-collection tick, 0x6e charge status snapshot. The wire frame's
  offsets 16-17 are the sub-second stamp (first read as a counter; 2,150 of
  2,150 events are on the hundredths grid) and 18-19 the body length. Added
  2026-12-29: 0x07 / 0x08 charging started / stopped, 0x0e double tap, 0x15 / 0x16
  pack attached / removed. From one captured wake on an MG: 0x39 (57) the armed
  alarm went off, then 0x3c (60) haptics fired. 0x3a (58) is the name for an
  alarm run by the app; no capture is cited for it.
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
- **Pairing.** The strap's own service refuses an unpaired link (see
  `Strap.BondState`); `Strap.onLinkProblem` with `.pairingNeeded` tells the app when that
  happens. Seen on an MG with an iPhone (2026-12-30): within 1 s on each of three
  connections outside pairing mode, while live heart rate came through. iOS asked nothing then; with the
  strap flashing, a new connection brought its question after 2 s and the hello right after
  accepting. *Remaining:* whether every strap and firmware does, and
  how an app can tell a missing pairing from another failure before trying.
- **Does the strap measure in pairing mode?** An MG's history had holes of 140
  and 268 seconds (2026-12-30) at the time its wearer tapped it into pairing mode, up to the
  pairing. Events were stored inside them, measurements almost none. The
  timing is all that points to pairing mode. *Settled by:* pairing mode
  switched on at a noted time on a strap that is worn, without pairing, and the
  history of those minutes.
- **A link without live heart rate.** Seen once on a 5.0 with firmware
  50.44.1.0 (2026-12-31): a drop, a link that failed while subscribing, and 38 s
  after the first drop a link on which every subscription was accepted and
  history, commands, haptics and events worked. No 0x2A37 value came on it for
  over an hour, nor a realtime frame after `armRealtimeHR()`, which was answered.
  Two relaunches of the app got the same link back from iOS, and
  switching the subscription off and on did not help. A new link did, within
  a second. `Strap.renewLink()` makes one. *Remaining:* the cause, and whether
  the two quick drops have to do with it. *Settled by:* the strap's own events
  and console around the next time it happens.
- **Heart rate broadcast switched off. Settled** (MG, 50.41.1.0, 2027-01-02). Worn,
  it accepted the 0x2A37 subscription and sent nothing, with 0 at body offset 101
  of its hello. After command `0x0E` with `01` the first value came within 0.5 s, on
  the same link, and on the next link offset 101 was 1 and values came at once.
  *Remaining:* whether this was also the cause of the silent 5.0 link above. There
  `armRealtimeHR()` was silent too, so probably not.
- **Not or hardly tried on a real strap.** The rules below are tested with
  made-up frames, and on a strap only where it says so:
  - the 30-second limit after which a quiet history sync ends (`.stalled`): a
    healthy strap may pause longer than that. It ended one sync on a 5.0
    (2026-12-30), rightly: the strap had sent only an END, and the next sync
    brought every record;
  - when only an END came: whether an ack with the strap's own bookmark, then
    `0x14` and `0x16`, makes it send the burst. Without the ack it did not (a 5.0,
    2026-12-30); after an ack with an older bookmark it did (an MG, 2026-12-29);
  - the abort (0x14) sent right after the ack of the burst that reaches
    `stopAfterRecords`: whether the strap still takes that ack. It did the one
    time a test script did this (MG, 2026-12-29, the 0x14 30 ms after the reply);
  - pairing on a link that is already up: whether it completes on the same link
    after Gosling subscribes again, or needs a new connection;
  - the reconnect cooldown while the app is in the background: how much of the
    30 seconds iOS gives, and whether a link made earlier answers;
  - reading without removing (`HistorySync.keepsRecords`): works on one MG when the download runs
    to its end (2026-12-30, six of six, up to everything it had: 16,881 records). An `abort()` in the middle of a burst left the bookmark
    where it was (once); the next complete download put it right. Open: whether the strap takes an older bookmark only
    after an END, or the `0x14` right behind it undid it; a 5.0. The empty dump another
    project saw after it may be the burst that names no place (an END of `FF`, MG, 2027-01-02);
  - `Strap.renewLink()`: whether the link after it is always a new one. Gosling
    connects once iOS no longer lists the strap as connected; the strap's own
    disconnected and connected events (0x0c, 0x0b) can prove it. Twice on a Mac (MG,
    2027-01-02) the hello came again, after 7.5 and 8.1 s; the first time the strap
    logged 0x0c in the second of the call, the second time we did not look. Open: an iPhone, the background, and a stuck link;
  - Bluetooth switched off and on under a live link. Once on an iPhone with a
    5.0 (2026-12-29, off for 10 minutes, app in the background): linked 1 s after
    it came back, hello 2 s later, and `onDisconnect` came twice. macOS is open.

  *Settled by:* one session on a strap for each.
- **Live steps for a whole day.** Other people report that the stream stops by
  itself after about 12 hours. *Settled by:* a strap left connected longer.
- **Locked straps.** A LOCKED strap answers the hello and refuses history
  and live streams. What else it accepts has not been tested.
- **WHOOP 4.0.** Out of scope on purpose: a different protocol, covered by other
  clients.

## What the harness will never claim

- It is **a** documented protocol, not **the** protocol. Three straps, three
  firmware versions, dozens of sessions. The sample is what it is, and
  the docs say so.
