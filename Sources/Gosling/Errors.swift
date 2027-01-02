import Foundation

/// The ways a strap session goes wrong, by name.
///
/// Every case here was measured on the test strap (0000000000, fw
/// 50.44.1.0) across dozens of sessions, not imagined. Naming them
/// is half of handling them: an app that knows its link went `deadLink`
/// waits out ``LinkEtiquette/reconnectCooldown`` instead of hammering a
/// strap that is still cleaning up.
///
/// The harness raises what it can detect today (write refusals, hello
/// states). The rest are documented so the failure has a name the moment
/// someone's app meets it.
public enum StrapError: Error, Equatable, Sendable {
    /// The strap took the write and answered nothing.
    ///
    /// Measured two ways into this: reconnecting 2-10s after a drop fails
    /// every cycle (the strap is still cleaning up), and an off-wrist but
    /// recently-worn strap takes writes and gives zero replies for minutes
    /// (the "half-asleep" state in ``LinkEtiquette/StrapState``). The fix
    /// is the same both times: wait out the cooldown, or wait for a wrist.
    case deadLink

    /// Connected, and the strap never gave a usable answer to the hello.
    ///
    /// Distinct from ``deadLink``: here even the hello never lands. Seen
    /// with a deeply asleep strap (writes do not even arrive) and with a
    /// strap whose BLE stack is up but firmware is not answering.
    ///
    /// Reported on ``Strap/onLinkProblem`` as
    /// ``Strap/LinkProblem/strapError(_:)``, after three hellos in 30 seconds
    /// without a usable answer.
    case silentStrap

    /// A write that never landed at all: the BLE write was accepted by the
    /// phone but the strap never saw it.
    ///
    /// Measured: a long off-wrist strap ("deep sleep") drops writes; a
    /// wrist shake or a `blueutil` power cycle revives it.
    case writeNeverLanded

    /// The strap disconnected on its own seconds after waking.
    ///
    /// Measured on every desk session: waking the strap opens a window
    /// of a few seconds (it streams the hello and buffered output), then
    /// it drops the link by itself. Session tools must retry writes inside
    /// that window, and the harness's auto-reconnect must tolerate it.
    case strapClosedWindow

    /// The strap rejected a payload: "error = 4" in its session log.
    ///
    /// The strap wants type+seq+code+params aligned to a 4-byte boundary.
    /// ``Frame/build(command:params:seq:)`` zero-pads so apps never hit this; the case exists
    /// because the strap's own rejection is part of the protocol's voice.
    case alignmentRejected(errorCode: UInt8)

    /// Something asked for a send while nothing was connected.
    case notConnected
}
