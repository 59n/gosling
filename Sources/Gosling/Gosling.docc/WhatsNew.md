# What's new

What each version of Gosling added, changed and fixed, newest first.

## 0.4.2 (2 January 2027)

**Added**

- **A new link on request.** ``Strap/renewLink()`` replaces a link that is up but no longer delivers something, such as
  live heart rate. It connects again only once the system has let go of the old link, and leaves a connect pending when
  iOS suspends the app. If the old link would not go, ``Strap/onLinkProblem`` reports
  ``Strap/LinkProblem/linkNotRenewed``. New: tried twice, on an MG from a Mac, on a link that was healthy.

**Fixed**

- **Straps on firmware 50.41 connect.** They refuse the newer form of the hello, and Gosling reported them as silent. It
  now asks again in the older form (issue #9). ``Hello/lock`` is nil then, because that form does not report it.
- **A sync with ``HistorySync/keepsRecords`` no longer stops too early.** The strap can send a burst without records that
  names no place in its storage. Gosling took that for the end and reported "complete, 0 records" while history was
  waiting. Nothing was lost: the next sync got it.
- ``HistorySync/progress`` no longer jumps to the end at such a burst.

**Upgrading from 0.4.1:** a `switch` over every ``Strap/LinkProblem`` without a `default` needs the new case.

## 0.4.1 (30 December 2026)

**Added**

- **Download progress.** ``HistorySync/progress`` says how far a history download is: a fraction from 0 to 1, and how
  much history is still to come. Read it at every `.burstEnd`.
- **What the strap holds.** ``HistorySync/range`` has the oldest and newest record on the strap and how much is waiting.
- **Reading without removing.** Set ``HistorySync/keepsRecords`` right after ``Strap/syncHistory()`` and the history
  stays on the strap for another app. ``HistorySync/bookmark`` and ``HistorySync/isBookmarkBack`` go with it; the rules
  are in the documentation of ``HistorySync``. Off unless you turn it on, and new: tried on one MG, not yet on a 5.0.

**Fixed**

- After an app was killed in the middle of a burst, the strap can answer the next sync with only an END, without the
  records. Gosling now tries to get it going again after about 5 seconds. If that does not work, the sync ends with
  `.stalled` as before and the next one brings the records.

**Upgrading from 0.4.0:** nothing to change.

## 0.4.0 (30 December 2026)

**Added**

- ``Strap/onLinkProblem`` tells your app why a connected strap does not work: it needs pairing, it refused a
  subscription, its service is missing, or it stays silent.
- ``Strap/onPowerChange`` reports Bluetooth going on and off.
- A new history event, `.stalled`: the strap went quiet and the sync ended. Nothing is lost, sync again later.
- Every stored record carries its whole frame in `rawFrame`, bytes nobody can read yet included.
- More fields in the stored records, among them ``HistoricalRecord/strideCentiseconds``,
  ``HistoricalRecord/lightSetting``, ``HistoricalRecord/spo2BurstMarker`` and ``RawEcgRecord/electrodeContact``.

**Changed**

- A history burst is acked only when it arrived whole.
- Commands wait for each other, and ``Strap/disconnect()`` drops the ones still waiting.
- ``Strap/connect(to:)`` works again after a drop or a failure, and switches when you give it another strap.
- The clock is set before ``Strap/onHello`` is called.
- Some fields have better names. The old names still work and the compiler points to the new ones.

**Fixed**

- Records that are cut short are refused instead of misread.
- Putting split notifications back together copes with lost and damaged pieces.

**Upgrading from 0.3.8:** a `switch` over every ``HistorySync/Event`` needs the new `.stalled` case. The full list is
in [MIGRATION.md](https://github.com/59n/gosling/blob/main/MIGRATION.md#from-gosling-038-or-earlier).

## 0.3.8 (27 December 2026)

- **Added:** ``Strap/wantsHeartRate`` turns the standard live heart rate off and on while connected.

## 0.3.7 (26 December 2026)

- **Added:** history events `.burstDamaged` and `.damagedFrame`. A damaged burst is no longer acked, so the strap
  sends it again.
- **Added:** motion and gravity from revision 22 records, and the part of a second in more record types.
- **Fixed:** the optical base value of ``RealtimeRecord`` is signed (`ppgBaseCode` is now an `Int32`).
- **Fixed:** automatic reconnecting works again after a new connect, and ``StrapBrowser`` can scan a second time.

## 0.3.6 (26 December 2026)

- **Fixed:** ECG fields are read only from the record revision that has them (issue #1).
- **Fixed:** ``RealtimeRecord`` has no heart rate. The byte read as one belongs to a motion value (issue #2).

## 0.3.5 (26 December 2026)

- **Added:** ``OpticalRecord`` reads the raw optical record, revision 20 (issue #8).
- **Fixed:** a connection attempt that gets stuck is cancelled and tried again.

## 0.3.4 (19 December 2026)

- **Added:** the documentation site.
- **Added:** ``HistoricalRecord/stepCounter``, and better names for two sleep state fields (issues #6 and #7).
- **Fixed:** SpO2 status codes are no longer read as percentages (issue #6).
- **Fixed:** a failed connect is tried again after the cooldown instead of ending there.

## 0.3.3 (16 December 2026)

- **Added:** the battery level, live, with ``Strap/batteryLevel`` and ``Strap/onBatteryLevel``.
- **Added:** ``Strap/disarmRealtimeHR()``.
- **Added:** history records Gosling cannot read reach your app as `.unparsedRecord` (issue #5).
- **Fixed:** commands were sent twice (issue #3).
- **Fixed:** the flags of the standard heart rate were read one bit off (issue #4).
- **Fixed:** a reconnect survives iOS suspending the app (issue #5).

## 0.3.2 (16 December 2026)

- **Added:** the strap's model, serial and firmware from its standard device information, in ``Strap/deviceInfo``.
- **Added:** ECG readings on the MG: the commands, and the order to send them in.

## 0.3.1 (16 December 2026)

- **Fixed:** after iOS relaunched an app, a hello that came too early made it send commands that went nowhere.

## 0.3.0 (15 December 2026)

- The first public version.
