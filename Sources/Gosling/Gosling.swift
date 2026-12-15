/// Gosling: a Swift harness for WHOOP 5.0 / MG straps.
///
/// # Why this exists
///
/// Every decoded field says in its doc comment what attests it (golden
/// capture bytes, capture statistics), every link timing is measured, and
/// what is not pinned yet is listed in UNKNOWNS.md instead of guessed.
///
/// # Status
///
/// v0.3.0: the CoreBluetooth transport, the protocol parsers, the history
/// sync, the fixtures and the simulator all exist and are tested. The
/// public surface is the curated command set (see ``Strap``); the raw
/// command write is internal, so nothing destructive is reachable from an
/// app. ``Gosling/LinkEtiquette`` carries the measured link manners.
///
/// # Usage
///
/// Scan, connect, and the hello fires itself:
///
/// ```swift
/// import Gosling
///
/// let strap = Strap()
/// strap.onHello = { hello in
///     print(hello.serial, hello.firmware)   // identity in one value
/// }
/// strap.connect(to: identifier)
/// ```
public enum Gosling {
    /// Semantic version of the harness.
    public static let version = "0.3.0"
}