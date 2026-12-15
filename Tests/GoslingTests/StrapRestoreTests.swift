import XCTest
@testable import Gosling

/// The state-restoration decision, tested without CoreBluetooth: the
/// adopt/reconnect/ignore call is a pure function over (restored
/// peripherals + target identifier), so it runs anywhere. The delegate
/// plumbing around it can only be proven on an iPhone (see
/// BackgroundUse), but the decision itself is pinned here.
final class StrapRestoreTests: XCTestCase {

    func testAdoptsConnectedWhenRestoredLinkIsUp() {
        let decision = Strap.restoreDecision(
            restored: [.init(identifier: "strap-A", isConnected: true),
                       .init(identifier: "strap-B", isConnected: true)],
            target: "strap-A")
        XCTAssertEqual(decision, .adoptConnected,
                       "a restored LIVE link is reattached, not reconnected")
    }

    func testAdoptsReconnectWhenRestoredLinkIsDown() {
        let decision = Strap.restoreDecision(
            restored: [.init(identifier: "strap-A", isConnected: false)],
            target: "strap-A")
        XCTAssertEqual(decision, .adoptReconnect,
                       "a restored dead link gets connect: on iOS a pending "
                       + "connect never times out, which is what overnight needs")
    }

    func testIgnoresForeignStraps() {
        let decision = Strap.restoreDecision(
            restored: [.init(identifier: "some-other-strap", isConnected: true)],
            target: "strap-A")
        XCTAssertEqual(decision, .ignore,
                       "restoration is per-app; a stranger's strap is left alone")
    }

    func testIgnoresWhenNothingRestored() {
        let decision = Strap.restoreDecision(restored: [], target: "strap-A")
        XCTAssertEqual(decision, .ignore)
    }

    func testIgnoresWhenNoTargetYet() {
        let decision = Strap.restoreDecision(
            restored: [.init(identifier: "strap-A", isConnected: true)],
            target: nil)
        XCTAssertEqual(decision, .ignore,
                       "connect(to:) has not named a target: nothing to match")
    }

    @MainActor
    func testRestoreIdentifierDefaultsToNil() {
        XCTAssertNil(Strap().restoreIdentifier,
                     "opt-in: no identifier means today's behaviour, link dies with the app")
    }

    @MainActor
    func testRestoreIdentifierIsStored() {
        let strap = Strap(restoreIdentifier: "com.example.strap")
        XCTAssertEqual(strap.restoreIdentifier, "com.example.strap")
    }
}