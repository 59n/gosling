import Foundation

/// The strap's own firmware alarm: it buzzes at an absolute instant even with the app
/// backgrounded or killed.
///
/// # Wire facts (the 5.0 / MG)
///
/// Four opcodes, all verified on hardware:
///
/// | opcode | name             | 5/MG payload                                        |
/// |--------|------------------|-----------------------------------------------------|
/// | 66     | SET_ALARM_TIME   | REVISION_4, 20 bytes (below)                        |
/// | 67     | GET_ALARM_TIME   | `[0x01]`, strap replies with its armed epoch        |
/// | 68     | RUN_ALARM        | REVISION_2 `[0x02, alarmId]`, fires the alarm now   |
/// | 69     | DISABLE_ALARM    | REVISION_2 `[0x02, 0xFF]`, disarms                  |
///
/// The 4.0 forms differ (rev1 9-byte arm, `[0x01]` run/disarm); the harness targets 5/MG
/// only, and every payload here is the 5/MG form.
///
/// # The REVISION_4 arm payload (20 bytes)
///
/// ```
/// [0]      0x04 (REVISION_4)
/// [1]      alarmId (default 1)
/// [2..5]   epoch seconds, u32 LE (the absolute instant of the wake)
/// [6..7]   subseconds, u16 LE = (ms % 1000) * 32768 / 1000 (1/32768-s fixed point)
/// [8..15]  haptic pattern: the canonical 47/152 effect pair + six zeros
/// [16..17] loop control, u16 LE, always 0
/// [18]     overallLoop = 7 (the long wake train)
/// [19]     duration = 30 (seconds)
/// [20]     crescendo = 1, present only when ``AlarmBuzz/crescendo`` is set
/// ```
///
/// Bytes 8...20 are the captured defaults; ``AlarmBuzz`` changes them within the
/// limits the firmware enforces.
///
/// One full wake chain HAS been captured on an MG: STRAP_DRIVEN_ALARM_EXECUTED (event 57)
/// then HAPTICS_FIRED (event 60), dismissed by double tap. It has not been shown to repeat,
/// so an app should not promise a wake from this alarm alone.
///
/// # No SET_CLOCK preamble
///
/// Unlike the 4.0's alarm path, the 5/MG arm does NOT re-set the clock first: the RTC
/// is already correct from the connect handshake / history sync (wire observation). Gosling clocks the strap on every hello anyway
/// (``Strap/autoClockOnHello``), so the instant is right.
public enum AlarmOpcode {
    /// SET_ALARM_TIME: arm the firmware alarm for an absolute instant.
    public static let arm: UInt8 = 66

    /// GET_ALARM_TIME: read back the currently-armed epoch. Payload `[0x01]`.
    public static let read: UInt8 = 67

    /// RUN_ALARM: fire the stored alarm's buzz right now.
    public static let run: UInt8 = 68

    /// DISABLE_ALARM: disarm the currently-armed alarm.
    public static let disarm: UInt8 = 69
}

/// How the alarm buzzes: the haptic part of the REVISION_4 arm body.
///
/// ``standard`` is the captured frame byte for byte (the 47/152 effect pair,
/// repeats 7, 30 seconds, no crescendo). Other values let an app pick its own
/// wake. The initialiser enforces the limits the 5/MG firmware checks before it
/// accepts an arm: exactly eight effects, each at most 251; repeats 0...7; with
/// repeats 7, a duration of 30...120 seconds. An accepted arm is not proof that a
/// pattern feels useful on the wrist; the effect vocabulary is still unmapped.
///
/// With `crescendo` set, the body grows a 21st byte (`0x01`), the staged
/// crescendo control. Without it the body stays 20 bytes, as captured.
public struct AlarmBuzz: Equatable, Sendable {
    /// The eight waveform effect bytes, played in order each round.
    public let effects: [UInt8]
    /// The overall loop count: 7 keeps the pattern going for ``durationSeconds``.
    public let repeats: UInt8
    /// The buzz length in seconds (30...120 when ``repeats`` is 7).
    public let durationSeconds: UInt8
    /// Staged crescendo control.
    public let crescendo: Bool

    /// The captured wake: 47/152, repeats 7, 30 seconds, no crescendo.
    public static let standard = AlarmBuzz(uncheckedEffects: HapticEncoder.waveformEffects,
                                           repeats: 7, durationSeconds: 30, crescendo: false)

    /// Returns nil for a buzz the firmware would refuse.
    public init?(effects: [UInt8], repeats: UInt8 = 7, durationSeconds: UInt8 = 30, crescendo: Bool = false) {
        guard effects.count == 8, effects.allSatisfy({ $0 <= 251 }), repeats <= 7 else { return nil }
        if repeats == 7, !(30...120).contains(durationSeconds) { return nil }
        self.init(uncheckedEffects: effects, repeats: repeats, durationSeconds: durationSeconds,
                  crescendo: crescendo)
    }

    private init(uncheckedEffects: [UInt8], repeats: UInt8, durationSeconds: UInt8, crescendo: Bool) {
        self.effects = uncheckedEffects
        self.repeats = repeats
        self.durationSeconds = durationSeconds
        self.crescendo = crescendo
    }
}

/// Builds 5/MG alarm payloads.
public enum AlarmEncoder {
    /// The REVISION_4 arm body (20 bytes). `wakeEpochMs` is the absolute instant of the
    /// wake, in milliseconds since 1970 (sub-ms precision is carried in the subseconds
    /// field). `alarmId` defaults to 1, the id every captured frame uses.
    ///
    /// Clamps rather than traps: a pre-1970 or post-2106 date saturates instead of
    /// crashing.
    ///
    /// `buzz` sets the haptic part; the default is the captured frame.
    public static func armPayload(wakeEpochMs: Int64, alarmId: UInt8 = 1,
                                  buzz: AlarmBuzz = .standard) -> [UInt8] {
        let seconds = UInt32(clamping: wakeEpochMs / 1000)
        let subseconds = UInt16(clamping: (max(0, wakeEpochMs % 1000) * 32768) / 1000)
        return [0x04, alarmId,
                UInt8(seconds & 0xFF), UInt8((seconds >> 8) & 0xFF),
                UInt8((seconds >> 16) & 0xFF), UInt8((seconds >> 24) & 0xFF),
                UInt8(subseconds & 0xFF), UInt8((subseconds >> 8) & 0xFF)]
            + buzz.effects
            + [0x00, 0x00, buzz.repeats, buzz.durationSeconds]   // loop control u16 LE, overallLoop, duration
            + (buzz.crescendo ? [0x01] : [])
    }

    /// Milliseconds since 1970 for ``armPayload(wakeEpochMs:alarmId:buzz:)``,
    /// clamped to what the wire can carry (1970 to early 2106). Converting an
    /// infinite or huge `Date` straight to an integer would crash the app.
    /// Not-a-number has no time at all and gives 1970.
    static func epochMs(_ date: Date) -> Int64 {
        let ms = (date.timeIntervalSince1970 * 1000).rounded()
        guard !ms.isNaN else { return 0 }
        return Int64(min(max(ms, 0), Double(UInt32.max) * 1000 + 999))
    }

    /// The REVISION_2 disarm body: `[0x02, 0xFF]`.
    public static func disarmPayload() -> [UInt8] { [0x02, 0xFF] }

    /// The REVISION_2 run-now body: `[0x02, alarmId]`.
    public static func runPayload(alarmId: UInt8 = 1) -> [UInt8] { [0x02, alarmId] }
}

extension Strap {
    /// Arm the strap's firmware alarm for `date`. The strap buzzes at that instant even
    /// with the app killed (event STRAP_DRIVEN_ALARM_EXECUTED=57, then HAPTICS_FIRED=60).
    ///
    /// Send this only when the link is up; a dropped write is simply lost, and the app
    /// should re-arm on the next connect. One captured wake chain exists on an MG; the
    /// behavior has not been shown to repeat, so keep a backup alarm for anything critical.
    ///
    /// `buzz` picks how it buzzes (``AlarmBuzz``); the default is the captured wake.
    /// `date` defaults to now, so always pass the wake time. A date before 1970
    /// or after early 2106 is clamped to that range, infinite ones included.
    @discardableResult
    public func armAlarm(at date: Date = Date(), alarmId: UInt8 = 1, buzz: AlarmBuzz = .standard) -> UInt8? {
        send(command: AlarmOpcode.arm,
             params: AlarmEncoder.armPayload(wakeEpochMs: AlarmEncoder.epochMs(date),
                                             alarmId: alarmId, buzz: buzz))
    }

    /// Read back the armed alarm (GET_ALARM_TIME). The reply is a COMMAND_RESPONSE on the
    /// command channel; its layout is undocumented on 5/MG, so parse it from your
    /// ``onFrame`` if you care (raw-first: the bytes are all there).
    @discardableResult
    public func readArmedAlarm() -> UInt8? {
        send(command: AlarmOpcode.read, params: [0x01])
    }

    /// Fire the stored alarm's buzz right now (RUN_ALARM, REVISION_2). The app-driven
    /// immediate buzz; event APP_DRIVEN_ALARM_EXECUTED=58.
    @discardableResult
    public func runAlarm(alarmId: UInt8 = 1) -> UInt8? {
        send(command: AlarmOpcode.run, params: AlarmEncoder.runPayload(alarmId: alarmId))
    }

    /// Disarm the currently-armed firmware alarm (DISABLE_ALARM, REVISION_2).
    @discardableResult
    public func disarmAlarm() -> UInt8? {
        send(command: AlarmOpcode.disarm, params: AlarmEncoder.disarmPayload())
    }
}