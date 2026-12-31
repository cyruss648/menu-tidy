import Foundation
import XCTest
@testable import MenuTidy

final class MenuBarLoginDiscoveryTests: XCTestCase {
    private let agent = "com.apple.MenuBarAgent"
    private let dock = "com.apple.dock"

    private func owner(_ bundle: String?, _ pid: Int32, at launch: TimeInterval,
                       name: String = "Fixture") -> MenuBarOwner {
        MenuBarOwner(pid: pid, bundleIdentifier: bundle, name: name, launchTime: launch)
    }

    private func delay(_ owners: [MenuBarOwner], at now: TimeInterval, supported: Bool = true) -> TimeInterval? {
        MenuBarLoginDiscovery.initialDelay(owners: owners, now: now, supportsTargetAccess: supported)
    }

    func testLoginWaitsUntilTwentySecondsAfterLatestMatchedHostWithAnEightSecondCap() {
        let start: TimeInterval = 1_800_000_000
        let hosts = [
            owner(agent, 1, at: start), owner("com.apple.controlcenter", 2, at: start),
            owner(dock, 3, at: start + 1), owner("com.apple.finder", 4, at: start + 1),
            owner("com.apple.systemuiserver", 5, at: start + 1)
        ]
        // Menu hosts at 08:40:53, desktop at 08:40:54, model started at 08:41:06.
        XCTAssertEqual(delay(hosts, at: start + 13), 8)
        XCTAssertEqual(delay(hosts, at: start + 1), 8)
        XCTAssertEqual(delay(hosts, at: start + 17.5), 3.5)
        XCTAssertEqual(delay(hosts, at: start + 20), 1)
        XCTAssertNil(delay(hosts, at: start + 21))
        XCTAssertNil(delay(hosts, at: start + 13, supported: false))
    }

    func testExactHostPairsInEitherLaunchOrderAndSkewBoundary() {
        for menu in [agent, "com.apple.controlcenter"] {
            for desktop in [dock, "com.apple.finder", "com.apple.systemuiserver"] {
                XCTAssertEqual(delay([owner(menu, 1, at: 100), owner(desktop, 2, at: 105)], at: 119), 6)
                XCTAssertEqual(delay([owner(desktop, 2, at: 100), owner(menu, 1, at: 105)], at: 119), 6)
                XCTAssertNil(delay([owner(menu, 1, at: 100), owner(desktop, 2, at: 105.01)], at: 119))
            }
        }
    }

    func testOnlyRecentPairedLaunchesCanExtendTheDeadline() {
        let hosts = [owner(agent, 1, at: 101), owner(dock, 2, at: 102),
                     owner("com.apple.controlcenter", 3, at: 104), owner("com.apple.finder", 4, at: 118)]
        XCTAssertEqual(delay(hosts, at: 120), 4)
        XCTAssertEqual(delay(Array(hosts.reversed()), at: 120), 4)
        XCTAssertNil(delay([owner(agent, 1, at: 99.99), owner(dock, 2, at: 104)], at: 120))
        XCTAssertNil(delay([owner(agent, 1, at: 100), owner(dock, 2, at: 100)], at: 120))
    }

    func testOrdinaryRestartsAndNamesAloneDoNotIndicateLogin() {
        let menu = owner(agent, 1, at: 119)
        let desktop = owner(dock, 2, at: 119)
        XCTAssertNil(delay([], at: 120))
        XCTAssertNil(delay([menu, owner(dock, 2, at: 10)], at: 120))
        XCTAssertNil(delay([menu, owner("dev.hdh.MenuTidy", 3, at: 119)], at: 120))
        XCTAssertNil(delay([menu, owner("com.apple.controlcenter", 3, at: 119)], at: 120))
        XCTAssertNil(delay([desktop, owner("com.apple.systemuiserver", 3, at: 119)], at: 120))
        XCTAssertNil(delay([desktop, owner(nil, 3, at: 119, name: "MenuBarAgent")], at: 120))
        XCTAssertNil(delay([menu, owner("org.example.Dock", 3, at: 119, name: "Dock")], at: 120))
        XCTAssertNil(delay([desktop, owner("com.apple.menubaragent", 3, at: 119)], at: 120))
    }

    func testInvalidEpochsOrNonDistinctProcessesCannotSupplyEvidence() {
        let menu = owner(agent, 1, at: 1)
        let desktop = owner(dock, 2, at: 1)
        for time in [TimeInterval.nan, .infinity, -.infinity, -1, 0] {
            XCTAssertNil(delay([menu, desktop], at: time))
            XCTAssertNil(delay([menu, owner(dock, 2, at: time)], at: 2))
            XCTAssertNil(delay([owner(agent, 1, at: time), desktop], at: 2))
            XCTAssertEqual(delay([menu, desktop, owner(dock, 3, at: time)], at: 2), 8)
        }
        XCTAssertNil(delay([menu, owner(dock, 2, at: 2.01)], at: 2))
        for pid: Int32 in [-1, 0, 1] {
            XCTAssertNil(delay([menu, owner(dock, pid, at: 1)], at: 2))
        }
    }
}
