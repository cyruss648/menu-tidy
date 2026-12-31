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

    private func permitsInventory(_ owners: [MenuBarOwner], at now: TimeInterval) -> Bool {
        MenuBarLoginDiscovery.permitsEarlyInventory(owners: owners, now: now)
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
        XCTAssertFalse(permitsInventory(hosts, at: start + 13))
        XCTAssertEqual(delay(hosts, at: start + 1), 8)
        XCTAssertEqual(delay(hosts, at: start + 17.5), 3.5)
        XCTAssertEqual(delay(hosts, at: start + 20), 1)
        XCTAssertNil(delay(hosts, at: start + 21))
        XCTAssertFalse(permitsInventory(hosts, at: start + 21))
        XCTAssertNil(delay(hosts, at: start + 13, supported: false))
    }

    func testEarlyInventoryRequiresSixtySecondsFromTheLastHostInEitherGroup() {
        for menu in [agent, "com.apple.controlcenter"] {
            for desktop in [dock, "com.apple.finder", "com.apple.systemuiserver"] {
                for hosts in [
                    [owner(menu, 1, at: 100), owner(desktop, 2, at: 110)],
                    [owner(desktop, 2, at: 100), owner(menu, 1, at: 110)]
                ] {
                    XCTAssertFalse(permitsInventory(hosts, at: 169.999))
                    XCTAssertTrue(permitsInventory(hosts, at: 170))
                    XCTAssertTrue(permitsInventory(hosts, at: 500))
                }
            }
        }
    }

    func testEarlyInventoryNeedsBothHostGroupsWithDistinctProcesses() {
        let menu = owner(agent, 1, at: 10)
        let desktop = owner(dock, 2, at: 10)
        XCTAssertFalse(permitsInventory([], at: 100))
        XCTAssertFalse(permitsInventory([menu], at: 100))
        XCTAssertFalse(permitsInventory([desktop], at: 100))
        XCTAssertFalse(permitsInventory([menu, owner("com.apple.controlcenter", 3, at: 10)], at: 100))
        XCTAssertFalse(permitsInventory([desktop, owner("com.apple.finder", 3, at: 10)], at: 100))
        XCTAssertFalse(permitsInventory([desktop, owner(nil, 3, at: 10, name: "MenuBarAgent")], at: 100))
        XCTAssertFalse(permitsInventory([menu, owner("org.example.Dock", 3, at: 10, name: "Dock")], at: 100))
        XCTAssertFalse(permitsInventory([menu, owner(dock, 1, at: 10)], at: 100))
        XCTAssertFalse(permitsInventory([menu, desktop, owner("com.apple.controlcenter", 2, at: 10)], at: 100))
    }

    func testAnyRestartedHostBlocksEarlyInventoryEvenAlongsideASettledPair() {
        let stable = [owner(agent, 1, at: 10), owner(dock, 2, at: 11)]
        for bundle in [agent, "com.apple.controlcenter", dock, "com.apple.finder", "com.apple.systemuiserver"] {
            let recent = owner(bundle, 3, at: 99)
            XCTAssertFalse(permitsInventory(stable + [recent], at: 100))
            XCTAssertFalse(permitsInventory([recent] + stable, at: 100))
            XCTAssertTrue(permitsInventory(stable + [recent], at: 159))
        }
        XCTAssertTrue(permitsInventory(stable + [owner("org.example.App", 3, at: 99)], at: 100))
    }

    func testInvalidClockOrAdditionalHostCannotAuthorizeEarlyInventory() {
        let stable = [owner(agent, 1, at: 10), owner(dock, 2, at: 11)]
        let invalidTimes = [TimeInterval.nan, .infinity, -.infinity, -1, 0]
        for now in invalidTimes {
            XCTAssertFalse(permitsInventory(stable, at: now))
        }
        for host in [agent, dock] {
            for time in invalidTimes + [101] {
                XCTAssertFalse(permitsInventory(stable + [owner(host, 3, at: time)], at: 100))
            }
            for pid: Int32 in [-1, 0] {
                XCTAssertFalse(permitsInventory(stable + [owner(host, pid, at: 10)], at: 100))
            }
        }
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
