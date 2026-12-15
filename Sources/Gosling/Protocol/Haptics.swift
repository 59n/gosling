/// The motor: making the strap buzz.
///
/// # Wire facts (the 5.0 / MG)
///
/// A 5/MG buzz is opcode **0x13**, NOT the 4.0's RUN_HAPTICS_PATTERN (79): a real-MG
/// capture showed the strap rejecting 79 with a COMMAND_RESPONSE of result 0x03. The
/// 12-byte payload is the 5.0 haptic body:
///
/// ```
/// [0]      0x01 (REVISION_1)
/// [1..8]   waveform effects: 47, 152, then six zeros (the canonical effect pair)
/// [9..10]  loop control for the effects, u16 LE, always 0 in every captured body
/// [11]     overallLoop: repeats that FOLLOW the first pulse
/// ```
///
/// The loop-count convention was measured, not guessed: writing 3 produced FOUR buzzes on a
/// real MG. ``HapticEncoder/notificationBuzz(loops:)`` writes `loops - 1`.
public enum HapticOpcode {
    /// RUN_HAPTIC_PATTERN (5.0): fire the notification buzz, `loops` pulses.
    public static let runBuzz: UInt8 = 0x13

    /// STOP_HAPTICS: stop an in-progress pattern. Payload `[0x00]`.
    public static let stopBuzz: UInt8 = 122
}

/// Builds 5/MG haptic payloads.
public enum HapticEncoder {
    /// The canonical waveform-effect pair, used by both the notification buzz and the
    /// wake alarm. Six trailing zeros complete the 8-byte effects field.
    public static let waveformEffects: [UInt8] = [47, 152, 0, 0, 0, 0, 0, 0]

    /// The 12-byte haptic pattern (cmd 0x13) body for `loops` buzzes.
    ///
    /// `loops` counts every pulse INCLUDING the first, so the wire byte is `loops - 1`.
    /// Clamped to 1...8 (`overallLoop` 0...7, the largest value any captured body
    /// evidences), and `loops: 0` never underflows.
    public static func notificationBuzz(loops: Int) -> [UInt8] {
        [0x01] + waveformEffects + [0x00, 0x00, UInt8(min(max(loops, 1), 8) - 1)]
    }
}

extension Strap {
    /// Buzz the motor `loops` times. Hardware-confirmed on a real 5/MG: asking for
    /// 3 produces three pulses (the wire byte is 2).
    ///
    /// - Returns: the frame sequence number the write went out with, nil when the link
    ///   is down (the write is dropped, same as every ``send(command:params:seq:)``).
    @discardableResult
    public func buzz(loops: Int = 1) -> UInt8? {
        send(command: HapticOpcode.runBuzz, params: HapticEncoder.notificationBuzz(loops: loops))
    }

    /// Stop an in-progress haptic pattern (cmd 122, payload `[0x00]`). Safe and reversible:
    /// it just silences the motor.
    @discardableResult
    public func stopBuzz() -> UInt8? {
        send(command: HapticOpcode.stopBuzz, params: [0x00])
    }
}