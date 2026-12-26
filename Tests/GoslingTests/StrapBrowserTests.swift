import XCTest
@testable import Gosling

/// The browser's restart decision as the pure plan (``ScanPlan``): a
/// start() after stop() must scan again on the kept manager, a stop()
/// before Bluetooth reached poweredOn must keep the power callback from
/// starting a scan, and a repeated start() while scanning is a no-op.
/// The CoreBluetooth callbacks themselves cannot run in `swift test`;
/// the plan they call is the decision.
final class StrapBrowserTests: XCTestCase {
    func testStartWithoutManagerCreatesIt() {
        XCTAssertEqual(ScanPlan.onStart(managerExists: false, poweredOn: false, isScanning: false),
                       .createManager)
    }

    func testStartAfterStopRescansWhenPoweredOn() {
        XCTAssertEqual(ScanPlan.onStart(managerExists: true, poweredOn: true, isScanning: false),
                       .scan,
                       "start() after stop() keeps the manager and scans again")
    }

    func testStartWhileBluetoothIsOffWaitsForPower() {
        XCTAssertEqual(ScanPlan.onStart(managerExists: true, poweredOn: false, isScanning: false),
                       .wait,
                       "the power callback scans once Bluetooth turns on")
    }

    func testRepeatedStartWhileScanningIsHarmless() {
        XCTAssertEqual(ScanPlan.onStart(managerExists: true, poweredOn: true, isScanning: true),
                       .wait,
                       "a scan already running is left alone")
    }

    func testPowerCallbackScansOnlyWhenWantedAndPoweredOn() {
        XCTAssertTrue(ScanPlan.scansOnPowerOn(wantsScan: true, poweredOn: true))
        XCTAssertFalse(ScanPlan.scansOnPowerOn(wantsScan: false, poweredOn: true),
                       "stop() before poweredOn keeps the browser stopped")
        XCTAssertFalse(ScanPlan.scansOnPowerOn(wantsScan: true, poweredOn: false),
                       "the callback fires for every power state; only poweredOn scans")
    }

    func testStartSetsTheWantedFlagAndStopClearsIt() {
        let browser = StrapBrowser()
        browser.start()
        XCTAssertTrue(browser.wantsScan, "start() wants a scan even before Bluetooth turns on")
        browser.stop()
        XCTAssertFalse(browser.wantsScan,
                       "stop() before poweredOn must keep the power callback from scanning")
        browser.start()
        XCTAssertTrue(browser.wantsScan, "a restart after stop wants a scan again")
    }
}