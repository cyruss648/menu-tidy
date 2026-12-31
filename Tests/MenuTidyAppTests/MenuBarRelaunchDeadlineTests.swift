import XCTest
@testable import MenuTidy

final class MenuBarRelaunchDeadlineTests: XCTestCase {
    @MainActor
    func testAlreadyExitedParentRequiresNoWaiting() {
        let accepted = MenuBarClientRecovery.waitForPreviousExit(
            hasEnded: { true }, uptime: { 100 },
            runLoop: { _ in XCTFail("The previous process already exited") })
        XCTAssertTrue(accepted)
    }

    @MainActor
    func testExitJustBeforeDeadlineIsAccepted() {
        var now = 100.0
        let accepted = MenuBarClientRecovery.waitForPreviousExit(
            hasEnded: { now > 100 }, uptime: { now },
            runLoop: { interval in
                XCTAssertEqual(interval, 0.05)
                now = 119.99
            })
        XCTAssertTrue(accepted)
    }

    @MainActor
    func testExitOnOrAfterDeadlineCannotTriggerRelaunch() {
        for wakeTime in [120.0, 120.25] {
            var now = 100.0
            let accepted = MenuBarClientRecovery.waitForPreviousExit(
                hasEnded: { now >= wakeTime }, uptime: { now },
                runLoop: { _ in now = wakeTime })
            XCTAssertFalse(accepted)
        }
    }

    @MainActor
    func testSlowIdentityCheckCannotAuthorizeExpiredRelaunch() {
        var now = 100.0
        let accepted = MenuBarClientRecovery.waitForPreviousExit(
            hasEnded: { now = 120.01; return true }, uptime: { now },
            runLoop: { _ in XCTFail("No further polling after expiry") })
        XCTAssertFalse(accepted)
    }

    @MainActor
    func testStillRunningParentOnlyWaitsForRemainingTime() {
        var now = 100.0
        var waits: [TimeInterval] = []
        let accepted = MenuBarClientRecovery.waitForPreviousExit(
            hasEnded: { false }, uptime: { now },
            runLoop: { interval in
                waits.append(interval)
                now = waits.count == 1 ? 119.99 : 120
            })
        XCTAssertFalse(accepted)
        XCTAssertEqual(waits.count, 2)
        XCTAssertEqual(waits.last ?? 0, 0.01, accuracy: 0.000001)
    }
}
