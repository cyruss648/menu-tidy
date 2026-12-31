import ApplicationServices
import Foundation
import MenuTidyCore
import XCTest
@testable import MenuTidy

final class MenuBarClientRecoveryIntegrationTests: XCTestCase {
    @MainActor
    func testRepeatedDeniedConnectionRecoversOnlyAfterFreshClientConfirmation() async throws {
        let f = try Fixture()
        defer { f.dispose() }
        var probes = 0
        var rechecks = 0
        var relaunches = 0
        f.system.probeFreshMenuBarClient = { owner in
            probes += 1
            XCTAssertEqual(owner.pid, f.owner.pid)
            return true
        }
        f.system.recheckDeniedOwner = { owner in
            XCTAssertEqual(probes, 1)
            XCTAssertEqual(owner, .init(pid: f.owner.pid, bundleIdentifier: f.bundle, launchTime: f.owner.launchTime))
            rechecks += 1
            return .stillDenied
        }
        f.model.onReconnectMenuBarClient = { showSettings, _ in
            XCTAssertFalse(showSettings)
            XCTAssertEqual(rechecks, 1)
            XCTAssertEqual(f.defaults.string(forKey: "menuBarClientRecoveryBoot.v1"),
                f.system.clientRecoveryBootIdentifier, "The budget must be persisted before an immediate quit")
            relaunches += 1
            return true
        }
        for attempt in 1...4 {
            await f.refresh()
            XCTAssertEqual(relaunches, attempt < 3 ? 0 : 1)
        }
        XCTAssertEqual(probes, 1)
        XCTAssertEqual(rechecks, 1)
        let row = try XCTUnwrap(f.model.managementItems.first)
        XCTAssertTrue(row.isAwaitingDiscovery)
        XCTAssertFalse(row.canMove)
        XCTAssertTrue(f.model.trayDiscoveryConnectionFailed(id: row.id))
        XCTAssertTrue(f.model.trayItemNeedsAttention(row))
        XCTAssertEqual(f.model.trayPlacementOutstandingCount, 1)
        XCTAssertEqual(f.model.trayPlacementGroup(id: row.id), .collapsible)
        XCTAssertTrue(f.system.visibilityBatches.isEmpty)
        XCTAssertEqual(f.system.panelPressCount, 0)
    }

    @MainActor
    func testSameBootBudgetSurvivesRelaunchButANewBootCanRecover() async throws {
        let f = try Fixture()
        defer { f.dispose() }
        f.defaults.set(f.system.clientRecoveryBootIdentifier, forKey: "menuBarClientRecoveryBoot.v1")
        var probes = 0
        var relaunches = 0
        f.system.probeFreshMenuBarClient = { _ in probes += 1; return true }
        f.model.onReconnectMenuBarClient = { _, _ in relaunches += 1; return true }
        for _ in 0..<4 { await f.refresh() }
        XCTAssertEqual(probes, 0)
        f.system.clientRecoveryBootIdentifier = "next-boot"
        await f.refresh()
        XCTAssertEqual(probes, 1)
        XCTAssertEqual(relaunches, 1)
    }

    @MainActor
    func testRefusedRelaunchHandoffRestoresTheBootBudget() async throws {
        let f = try Fixture()
        defer { f.dispose() }
        f.system.probeFreshMenuBarClient = { _ in true }
        f.model.onReconnectMenuBarClient = { _, _ in false }
        for _ in 0..<3 { await f.refresh() }
        XCTAssertNil(f.defaults.string(forKey: "menuBarClientRecoveryBoot.v1"))
        XCTAssertNotNil(f.model.managementError)
        XCTAssertFalse(f.model.isReconnectingMenuBarClient)

        f.model.settingsVisible = true
        var retried = false
        f.model.onReconnectMenuBarClient = { showSettings, _ in
            XCTAssertTrue(showSettings)
            retried = true
            return true
        }
        let row = try XCTUnwrap(f.model.managementItems.first)
        f.model.reconnectMenuBarClient(id: row.id)
        await f.model.waitForTestingOperations()
        XCTAssertTrue(retried)
        XCTAssertEqual(f.defaults.string(forKey: "menuBarClientRecoveryBoot.v1"),
                       f.system.clientRecoveryBootIdentifier)
    }

    @MainActor
    func testFifteenDeniedApplicationsShareOneRefusedHandoffAndAllowExplicitRetry() async throws {
        let f = try Fixture(deniedOwnerCount: 15)
        defer { f.dispose() }
        let key = "menuBarClientRecoveryBoot.v1"
        f.defaults.set("previous-boot", forKey: key)
        let choices = f.defaults.data(forKey: "nativeTrayChoices.v1")
        var probes: [MenuBarClientRecoveryPolicy.Owner] = []
        var handoffs: [Bool] = []
        var scans = 0
        f.system.beforeScan = { scans += 1 }
        f.system.probeFreshMenuBarClient = { owner in
            XCTAssertTrue(owner.isValid)
            probes.append(owner)
            return true
        }
        f.model.onReconnectMenuBarClient = { showSettings, _ in
            XCTAssertEqual(f.defaults.string(forKey: key), f.system.clientRecoveryBootIdentifier)
            handoffs.append(showSettings)
            return showSettings
        }
        // Every owner continuously returns apiDisabled. A refused handoff
        // cannot be retried automatically by walking the remaining owners.
        for _ in 0..<20 { await f.refresh() }
        let rows = f.model.managementItems
        XCTAssertEqual(rows.count, 15)
        XCTAssertEqual(Set(rows.compactMap(\.bundleIdentifier)), f.system.runningBundles)
        XCTAssertTrue(rows.allSatisfy {
            f.model.trayDiscoveryConnectionFailed(id: $0.id) && f.model.trayPlacementGroup(id: $0.id) != .visible
        })
        XCTAssertEqual(f.model.trayPlacementOutstandingCount, 15)
        XCTAssertEqual(scans, 20)
        XCTAssertEqual(probes.count, 1)
        XCTAssertEqual(handoffs, [false])
        XCTAssertFalse(f.model.isReconnectingMenuBarClient)
        XCTAssertEqual(f.defaults.string(forKey: key), "previous-boot")

        // Only the ordinary low-frequency discovery scan remains scheduled.
        f.system.uptime += 1
        try XCTUnwrap(f.system.maintenanceTimer).fire()
        await f.model.waitForTestingOperations()
        XCTAssertEqual(scans, 20)
        f.system.uptime += 59
        try XCTUnwrap(f.system.maintenanceTimer).fire()
        await f.model.waitForTestingOperations()
        XCTAssertEqual(scans, 21)
        XCTAssertEqual(probes.count, 1)
        XCTAssertEqual(handoffs, [false])
        XCTAssertEqual(f.defaults.string(forKey: key), "previous-boot")

        let first = try XCTUnwrap(probes.first)
        let other = try XCTUnwrap(rows.first { $0.bundleIdentifier != first.bundleIdentifier })
        f.model.settingsVisible = true
        f.model.reconnectMenuBarClient(id: other.id)
        f.model.reconnectMenuBarClient(id: other.id)
        await f.model.waitForTestingOperations()
        XCTAssertEqual(probes.count, 2)
        XCTAssertEqual(probes.last?.bundleIdentifier, other.bundleIdentifier)
        XCTAssertEqual(handoffs, [false, true])
        XCTAssertFalse(f.model.isReconnectingMenuBarClient)
        XCTAssertEqual(f.defaults.string(forKey: key), f.system.clientRecoveryBootIdentifier)
        XCTAssertEqual(f.defaults.data(forKey: "nativeTrayChoices.v1"), choices)
        XCTAssertTrue(f.system.visibilityBatches.isEmpty)
        XCTAssertEqual(f.system.panelPressCount, 0)

        f.model.settingsVisible = false
        f.system.identities.removeAll()
        f.system.runningBundles.removeAll()
        f.system.ownerReadFailures.removeAll()
        await f.refresh()
        XCTAssertNil(f.system.maintenanceTimer)
        XCTAssertEqual(probes.count, 2)
    }

    @MainActor
    func testManualReconnectOnlyMarksItsOwnRowAndWaitsForRefresh() async throws {
        let f = try Fixture(deniedOwnerCount: 15)
        defer { f.dispose() }
        f.model.settingsVisible = true
        await f.refresh()
        let rows = f.model.managementItems
        let selected = try XCTUnwrap(rows.last)
        XCTAssertEqual(rows.count, 15)
        XCTAssertTrue(f.model.canReconnectMenuBarClient)
        var probes = 0
        f.system.probeFreshMenuBarClient = { owner in
            probes += 1
            XCTAssertEqual(owner.bundleIdentifier, selected.bundleIdentifier)
            XCTAssertEqual(rows.filter { f.model.isCheckingMenuBarClient(id: $0.id) }.map(\.id), [selected.id])
            XCTAssertFalse(f.model.canReconnectMenuBarClient)
            XCTAssertFalse(f.model.canAutomaticallyInstallUpdate)
            return false
        }
        f.model.refreshMenuItems()
        XCTAssertFalse(f.model.canReconnectMenuBarClient)
        f.model.reconnectMenuBarClient(id: selected.id)
        await f.model.waitForTestingOperations()
        XCTAssertEqual(probes, 0)
        XCTAssertTrue(f.model.canReconnectMenuBarClient)
        f.model.reconnectMenuBarClient(id: selected.id)
        f.model.reconnectMenuBarClient(id: rows[0].id)
        await f.model.waitForTestingOperations()
        XCTAssertEqual(probes, 1)
        XCTAssertFalse(rows.contains { f.model.isCheckingMenuBarClient(id: $0.id) })
        XCTAssertTrue(f.model.canReconnectMenuBarClient)
    }

    @MainActor
    func testRefusalSuppressesOneFailureEpisodeUntilReadsRecover() async throws {
        let f = try Fixture(deniedOwnerCount: 2)
        defer { f.dispose() }
        let failures = f.system.ownerReadFailures
        var probes = 0
        var handoffs = 0
        f.system.probeFreshMenuBarClient = { _ in probes += 1; return true }
        f.model.onReconnectMenuBarClient = { _, _ in handoffs += 1; return false }
        for _ in 0..<5 { await f.refresh() }
        XCTAssertEqual(handoffs, 1)

        // An incremental scan that queried neither owner proves no recovery.
        f.system.enumerationOwners = []
        f.system.ownerReadFailures = []
        await f.refresh()
        f.system.enumerationOwners = nil
        f.system.ownerReadFailures = failures
        for _ in 0..<5 { await f.refresh() }
        XCTAssertEqual(probes, 1)
        XCTAssertEqual(handoffs, 1)

        f.system.ownerReadFailures = []
        for _ in 0..<4 { await f.refresh() }
        XCTAssertEqual(f.model.trayPlacementOutstandingCount, 0)
        f.system.ownerReadFailures = failures
        for _ in 0..<6 { await f.refresh() }
        XCTAssertEqual(probes, 2)
        XCTAssertEqual(handoffs, 2)
        XCTAssertNil(f.defaults.string(forKey: "menuBarClientRecoveryBoot.v1"))
    }

    @MainActor
    func testAmbiguousDeniedBundleCannotStarveAnotherApplication() async throws {
        let f = try Fixture(deniedOwnerCount: 2)
        defer { f.dispose() }
        let other = try XCTUnwrap(f.system.ownerReadFailures.first { $0.owner.pid > f.owner.pid }?.owner)
        f.addDeniedSiblingWithLowerPID()
        var probes: [Int32] = []
        var handoffs = 0
        f.system.probeFreshMenuBarClient = { owner in
            probes.append(owner.pid)
            return owner.pid == other.pid
        }
        f.model.onReconnectMenuBarClient = { _, valid in
            XCTAssertTrue(valid())
            handoffs += 1
            return true
        }
        for _ in 0..<8 { await f.refresh() }
        XCTAssertEqual(probes.filter { $0 == other.pid }.count, 1)
        XCTAssertLessThanOrEqual(probes.filter { $0 != other.pid }.count, 1)
        XCTAssertEqual(handoffs, 1)
        XCTAssertEqual(f.defaults.string(forKey: "menuBarClientRecoveryBoot.v1"),
                       f.system.clientRecoveryBootIdentifier)
    }

    @MainActor
    func testObservedIconSuppressesProbesForDeniedSiblingInTheSameBundle() async throws {
        let f = try Fixture()
        defer { f.dispose() }
        f.system.ownerReadFailures = []
        f.addDeniedSiblingWithLowerPID()
        f.system.snapshots = [MenuBarItemSnapshot(id: "owner", processIdentifier: f.owner.pid,
            name: "Fixture", ownerName: "Fixture", bundleIdentifier: f.bundle,
            frame: CGRect(x: 0, y: 0, width: 24, height: 24), hasReliableGeometry: true,
            canMove: true, detail: "", persistentIdentity: false, ownIdentifier: nil)]
        var probes = 0
        f.system.probeFreshMenuBarClient = { _ in probes += 1; return false }
        for _ in 0..<8 { await f.refresh() }
        let row = try XCTUnwrap(f.model.managementItems.first)
        XCTAssertEqual(row.id, "owner")
        XCTAssertFalse(row.isAwaitingDiscovery)
        XCTAssertEqual(probes, 0)
        XCTAssertNil(f.defaults.string(forKey: "menuBarClientRecoveryBoot.v1"))
    }

    @MainActor
    func testNoIconOrFailedIndependentCheckNeverRelaunches() async throws {
        for hasFailure in [false, true] {
            let f = try Fixture()
            defer { f.dispose() }
            if !hasFailure { f.system.ownerReadFailures = [] }
            var probes = 0
            f.system.probeFreshMenuBarClient = { _ in probes += 1; return false }
            f.system.recheckDeniedOwner = { _ in
                XCTFail("Only a successful fresh-client probe warrants another local read")
                return .unconfirmed
            }
            f.model.onReconnectMenuBarClient = { _, _ in XCTFail("An absent icon is not a broken client"); return true }
            for _ in 0..<5 { await f.refresh() }
            XCTAssertEqual(probes, hasFailure ? 1 : 0)
        }
    }

    @MainActor
    func testMissingOwnerTrustBlocksAutomaticAndManualProbesUntilExplicitRetryAfterGrant() async throws {
        let f = try Fixture()
        defer { f.dispose() }
        let key = "menuBarClientRecoveryBoot.v1"
        f.defaults.set("previous-boot", forKey: key)
        var granted = false
        var trustChecks = 0
        var probes = 0
        var rechecks = 0
        var handoffs: [Bool] = []
        f.system.ownerTrustAllowsProbe = { owner in
            XCTAssertEqual(owner, .init(pid: f.owner.pid, bundleIdentifier: f.bundle, launchTime: f.owner.launchTime))
            trustChecks += 1
            return granted
        }
        f.system.probeFreshMenuBarClient = { _ in probes += 1; return true }
        f.system.recheckDeniedOwner = { _ in rechecks += 1; return .stillDenied }
        f.model.onReconnectMenuBarClient = { showSettings, _ in handoffs.append(showSettings); return true }
        for _ in 0..<3 { await f.refresh() }
        XCTAssertEqual(trustChecks, 1)
        XCTAssertEqual(probes, 0)
        XCTAssertEqual(f.defaults.string(forKey: key), "previous-boot")

        f.model.settingsVisible = true
        let row = try XCTUnwrap(f.model.managementItems.first)
        f.model.reconnectMenuBarClient(id: row.id)
        await f.model.waitForTestingOperations()
        XCTAssertEqual(trustChecks, 2)
        XCTAssertEqual(probes, 0)
        XCTAssertEqual(rechecks, 0)
        XCTAssertTrue(handoffs.isEmpty)
        XCTAssertFalse(f.model.isReconnectingMenuBarClient)
        XCTAssertEqual(f.defaults.string(forKey: key), "previous-boot")

        granted = true
        f.model.reconnectMenuBarClient(id: row.id)
        await f.model.waitForTestingOperations()
        XCTAssertEqual(trustChecks, 3)
        XCTAssertEqual(probes, 1)
        XCTAssertEqual(rechecks, 1)
        XCTAssertEqual(handoffs, [true])
        XCTAssertEqual(f.defaults.string(forKey: key), f.system.clientRecoveryBootIdentifier)
    }

    @MainActor
    func testSessionUnavailableBeforeLockNotificationSkipsLocalReadAfterFreshProbe() async throws {
        let f = try Fixture()
        defer { f.dispose() }
        var probes = 0
        var rechecks = 0
        f.system.probeFreshMenuBarClient = { _ in
            probes += 1
            // The system is already locked, but the model has not received the notification.
            f.system.desktopSessionAvailable = false
            return true
        }
        f.system.recheckDeniedOwner = { _ in rechecks += 1; return .stillDenied }
        f.model.onReconnectMenuBarClient = { _, _ in
            XCTFail("A locked desktop cannot authorize recovery")
            return true
        }
        for _ in 0..<3 { await f.refresh() }
        XCTAssertEqual(probes, 1)
        XCTAssertEqual(rechecks, 0)
        XCTAssertFalse(f.model.isReconnectingMenuBarClient)
        XCTAssertNil(f.defaults.string(forKey: "menuBarClientRecoveryBoot.v1"))
    }

    @MainActor
    func testReadableLocalOwnerAfterFreshProbeRefreshesOnceWithoutRelaunch() async throws {
        for manual in [false, true] {
            let f = try Fixture()
            defer { f.dispose() }
            f.model.settingsVisible = manual
            var scans = 0
            var rechecks = 0
            f.system.beforeScan = { if f.model.isRefreshing { scans += 1 } }
            f.system.probeFreshMenuBarClient = { _ in true }
            f.system.recheckDeniedOwner = { owner in
                rechecks += 1
                f.system.ownerReadFailures = []
                f.system.snapshots = [MenuBarItemSnapshot(id: "owner", processIdentifier: owner.pid,
                    name: "Fixture", ownerName: "Fixture", bundleIdentifier: owner.bundleIdentifier,
                    frame: CGRect(x: 0, y: 0, width: 24, height: 24), hasReliableGeometry: true,
                    canMove: true, detail: "", persistentIdentity: false, ownIdentifier: nil)]
                return .readable
            }
            f.model.onReconnectMenuBarClient = { _, _ in
                XCTFail("The original client can already read this icon")
                return true
            }
            for _ in 0..<3 { await f.refresh() }
            if manual {
                XCTAssertEqual(rechecks, 0)
                let row = try XCTUnwrap(f.model.managementItems.first)
                f.model.reconnectMenuBarClient(id: row.id)
            }
            await f.model.waitForTestingOperations()
            XCTAssertEqual(rechecks, 1)
            XCTAssertEqual(scans, 4)
            let row = try XCTUnwrap(f.model.managementItems.first)
            XCTAssertEqual(row.id, "owner")
            XCTAssertEqual(row.group, .collapsible)
            XCTAssertFalse(row.isAwaitingDiscovery)
            XCTAssertFalse(f.model.trayDiscoveryConnectionFailed(id: row.id))
            XCTAssertFalse(f.model.isReconnectingMenuBarClient)
            XCTAssertNil(f.defaults.string(forKey: "menuBarClientRecoveryBoot.v1"))
        }
    }

    @MainActor
    func testReadableRecheckFollowedByAnotherDenialRefreshesOnlyOnceAndAllowsManualRetry() async throws {
        let f = try Fixture()
        defer { f.dispose() }
        var scans = 0
        var probes = 0
        var rechecks = 0
        var handoffs: [Bool] = []
        f.system.beforeScan = { scans += 1 }
        f.system.probeFreshMenuBarClient = { _ in probes += 1; return true }
        f.system.recheckDeniedOwner = { _ in
            rechecks += 1
            // The targeted read succeeds once, but the inventory still returns apiDisabled.
            return rechecks == 1 ? .readable : .stillDenied
        }
        f.model.onReconnectMenuBarClient = { showSettings, _ in handoffs.append(showSettings); return true }
        for _ in 0..<3 { await f.refresh() }
        await f.model.waitForTestingOperations()
        XCTAssertEqual(scans, 4)
        XCTAssertEqual(probes, 1)
        XCTAssertEqual(rechecks, 1)
        for _ in 0..<3 { await f.refresh() }
        XCTAssertEqual(scans, 7)
        XCTAssertEqual(probes, 1)
        XCTAssertEqual(rechecks, 1)
        XCTAssertTrue(handoffs.isEmpty)
        XCTAssertFalse(f.model.isReconnectingMenuBarClient)
        XCTAssertNil(f.defaults.string(forKey: "menuBarClientRecoveryBoot.v1"))

        f.model.settingsVisible = true
        let row = try XCTUnwrap(f.model.managementItems.first)
        XCTAssertTrue(f.model.trayDiscoveryConnectionFailed(id: row.id))
        f.model.reconnectMenuBarClient(id: row.id)
        await f.model.waitForTestingOperations()
        XCTAssertEqual(scans, 7)
        XCTAssertEqual(probes, 2)
        XCTAssertEqual(rechecks, 2)
        XCTAssertEqual(handoffs, [true])
        XCTAssertEqual(f.defaults.string(forKey: "menuBarClientRecoveryBoot.v1"), f.system.clientRecoveryBootIdentifier)
    }

    @MainActor
    func testUnconfirmedLocalReadBoundsAutomaticChecksAndAllowsManualRetry() async throws {
        let f = try Fixture()
        defer { f.dispose() }
        let key = "menuBarClientRecoveryBoot.v1"
        f.defaults.set("previous-boot", forKey: key)
        var probes = 0
        var rechecks = 0
        var scans = 0
        var handoffs: [Bool] = []
        f.system.beforeScan = { scans += 1 }
        f.system.probeFreshMenuBarClient = { _ in probes += 1; return true }
        f.system.recheckDeniedOwner = { _ in
            rechecks += 1
            return rechecks == 1 ? .unconfirmed : .stillDenied
        }
        f.model.onReconnectMenuBarClient = { showSettings, _ in handoffs.append(showSettings); return true }
        for _ in 0..<8 { await f.refresh() }
        XCTAssertEqual(scans, 8)
        XCTAssertEqual(probes, 1)
        XCTAssertEqual(rechecks, 1)
        XCTAssertTrue(handoffs.isEmpty)
        XCTAssertEqual(f.defaults.string(forKey: key), "previous-boot")
        XCTAssertFalse(f.model.isReconnectingMenuBarClient)

        f.model.settingsVisible = true
        let row = try XCTUnwrap(f.model.managementItems.first)
        XCTAssertTrue(f.model.trayDiscoveryConnectionFailed(id: row.id))
        f.model.reconnectMenuBarClient(id: row.id)
        await f.model.waitForTestingOperations()
        XCTAssertEqual(probes, 2)
        XCTAssertEqual(rechecks, 2)
        XCTAssertEqual(handoffs, [true])
        XCTAssertEqual(f.defaults.string(forKey: key), f.system.clientRecoveryBootIdentifier)
    }

    @MainActor
    func testLockOrOwnerReplacementDuringLocalRecheckInvalidatesRefreshAndRelaunch() async throws {
        for locks in [false, true] {
            for readable in [false, true] {
                let f = try Fixture()
                defer { f.dispose() }
                var rechecks = 0
                var scans = 0
                f.system.beforeScan = { scans += 1 }
                f.system.probeFreshMenuBarClient = { _ in true }
                f.system.recheckDeniedOwner = { owner in
                    rechecks += 1
                    await Task.yield()
                    if locks {
                        f.model.setDesktopSessionAvailableForTesting(false)
                    } else {
                        f.system.identities["owner"] = .init(id: "owner", pid: owner.pid,
                            bundleIdentifier: owner.bundleIdentifier, launchTime: owner.launchTime + 1)
                    }
                    return readable ? .readable : .stillDenied
                }
                f.model.onReconnectMenuBarClient = { _, _ in
                    XCTFail("A stale local read cannot authorize a relaunch")
                    return true
                }
                for _ in 0..<3 { await f.refresh() }
                XCTAssertEqual(rechecks, 1)
                XCTAssertEqual(scans, 3)
                XCTAssertFalse(f.model.isReconnectingMenuBarClient)
                XCTAssertNil(f.defaults.string(forKey: "menuBarClientRecoveryBoot.v1"))
            }
        }
    }

    @MainActor
    func testOrdinaryAbsenceAfterAConnectionErrorClearsAttentionWithoutRestarting() async throws {
        let f = try Fixture(); defer { f.dispose() }
        await f.refresh()
        let failed = try XCTUnwrap(f.model.managementItems.first)
        XCTAssertTrue(f.model.trayItemNeedsAttention(failed))
        f.system.ownerReadFailures = [MenuBarOwnerReadFailure(owner: f.owner, error: AXError.noValue.rawValue)]
        f.model.onReconnectMenuBarClient = { _, _ in
            XCTFail("A cleared connection error must not restart Menu Tidy")
            return true
        }
        for _ in 0..<4 { await f.refresh() }
        XCTAssertTrue(f.model.managementItems.isEmpty)
        let absent = try XCTUnwrap(f.model.items.first)
        XCTAssertFalse(absent.isAvailable)
        XCTAssertTrue(absent.isAwaitingDiscovery)
        XCTAssertFalse(absent.isPending)
        XCTAssertFalse(f.model.trayItemNeedsAttention(absent))
        XCTAssertFalse(f.model.trayDiscoveryConnectionFailed(id: absent.id))
        XCTAssertEqual(f.model.trayPlacementOutstandingCount, 0)
        XCTAssertNil(f.defaults.string(forKey: "menuBarClientRecoveryBoot.v1"))
    }

    @MainActor
    func testManagementWindowRequiresExplicitReconnectAndReopensAfterRecovery() async throws {
        let f = try Fixture()
        defer { f.dispose() }
        f.model.settingsVisible = true
        var relaunches = 0
        f.system.probeFreshMenuBarClient = { _ in true }
        f.model.onReconnectMenuBarClient = { showSettings, _ in
            XCTAssertTrue(showSettings)
            relaunches += 1
            return true
        }
        for _ in 0..<4 { await f.refresh() }
        XCTAssertEqual(relaunches, 0)
        let row = try XCTUnwrap(f.model.managementItems.first)
        f.model.reconnectMenuBarClient(id: row.id)
        await f.model.waitForTestingOperations()
        XCTAssertEqual(relaunches, 1)
    }

    @MainActor
    func testLockOrOwnerReplacementDuringIndependentCheckCannotRelaunch() async throws {
        for locks in [false, true] {
            let f = try Fixture()
            defer { f.dispose() }
            f.system.probeFreshMenuBarClient = { _ in
                if locks { f.model.setDesktopSessionAvailableForTesting(false) }
                else {
                    f.system.identities["owner"] = ObservedItemGroupHistory.Identity(
                        id: "owner", pid: f.owner.pid, bundleIdentifier: f.bundle, launchTime: 200)
                }
                return true
            }
            f.model.onReconnectMenuBarClient = { _, _ in XCTFail("Stale probe cannot authorize a relaunch"); return true }
            for _ in 0..<3 { await f.refresh() }
        }
    }

    @MainActor
    func testDeferredRelaunchRechecksSessionOwnerAndUserInteractionBeforeSpendingBudget() async throws {
        enum Interruption: CaseIterable, Sendable { case locked, replaced, settings, tray }
        for interruption in Interruption.allCases {
            let f = try Fixture()
            defer { f.dispose() }
            let key = "menuBarClientRecoveryBoot.v1"
            f.defaults.set("previous-boot", forKey: key)
            var probes = 0
            f.system.probeFreshMenuBarClient = { _ in
                probes += 1
                // Queue this event ahead of the model's handoff on the same
                // run loop. Nothing changes during the probe itself.
                RunLoop.main.perform(inModes: [.default]) {
                    MainActor.assumeIsolated {
                        XCTAssertTrue(f.model.isReconnectingMenuBarClient)
                        XCTAssertEqual(f.defaults.string(forKey: key), "previous-boot")
                        switch interruption {
                        case .locked: f.model.setDesktopSessionAvailableForTesting(false)
                        case .replaced:
                            f.system.identities["owner"] = .init(id: "owner", pid: f.owner.pid,
                                bundleIdentifier: f.bundle, launchTime: f.owner.launchTime + 1)
                        case .settings: f.model.settingsVisible = true
                        case .tray: f.model.showIconPanelFromControl()
                        }
                    }
                }
                return true
            }
            f.model.onReconnectMenuBarClient = { _, _ in
                XCTFail("A stale handoff must not quit after \(interruption)")
                return true
            }
            for _ in 0..<8 {
                await f.refresh()
                if probes > 0 { break }
            }
            XCTAssertEqual(probes, 1)
            XCTAssertFalse(f.model.isReconnectingMenuBarClient)
            XCTAssertEqual(f.defaults.string(forKey: key), "previous-boot")
            XCTAssertTrue(f.system.visibilityBatches.isEmpty)
            switch interruption {
            case .locked: XCTAssertFalse(f.system.desktopSessionAvailable)
            case .replaced: XCTAssertEqual(f.system.identities["owner"]?.launchTime, f.owner.launchTime + 1)
            case .settings: XCTAssertTrue(f.model.settingsVisible)
            case .tray: XCTAssertTrue(f.model.isPanelPresented)
            }
        }
    }

    @MainActor
    func testTerminationDrainsCancelledRefreshAndRejectsReentrantWorkUntilExit() async throws {
        let f = try Fixture()
        defer { f.dispose() }
        await f.refresh()
        let row = try XCTUnwrap(f.model.managementItems.first)
        XCTAssertTrue(f.model.trayDiscoveryConnectionFailed(id: row.id))
        f.system.managedBundles = [f.bundle]
        f.system.allowed[f.bundle] = false
        let choices = f.defaults.data(forKey: "nativeTrayChoices.v1")
        XCTAssertTrue(f.model.requiresTerminationCleanup)
        f.system.probeFreshMenuBarClient = { _ in XCTFail("Probe during cleanup"); return false }
        f.system.beforeScan = { XCTFail("New scan during cleanup") }
        f.system.beforeRestore = {
            XCTAssertFalse(f.model.isRefreshing)
            XCTAssertNil(f.model.operationStartedAt)
            XCTAssertFalse(f.model.operationCancellationRequested)
            XCTAssertFalse(f.model.trayPlacementSelectionAllowed)
            f.model.refreshMenuItems()
            f.model.reconnectMenuBarClient(id: row.id)
            f.model.toggleVisibility()
            XCTAssertFalse(f.model.isPanelPresented)
            f.model.showIconPanelFromControl()
            XCTAssertFalse(f.model.isPanelPresented)
            XCTAssertFalse(f.model.isReconnectingMenuBarClient)
            XCTAssertFalse(f.model.isRefreshing)
        }
        f.model.refreshMenuItems()
        f.model.cancelCurrentOperation()
        XCTAssertTrue(f.model.operationCancellationRequested)
        var committed = false
        let canTerminate = await f.model.prepareForTermination(commitRelaunch: {
            XCTAssertEqual(f.system.restoredBundles, [f.bundle])
            XCTAssertTrue(f.system.managedBundles.isEmpty)
            XCTAssertFalse(f.model.trayPlacementSelectionAllowed)
            committed = true
            return true
        })
        XCTAssertTrue(canTerminate)
        XCTAssertTrue(committed)
        f.model.refreshMenuItems()
        f.model.toggleVisibility()
        XCTAssertFalse(f.model.isPanelPresented)
        XCTAssertFalse(f.model.isRefreshing)
        XCTAssertFalse(f.model.trayPlacementSelectionAllowed)
        XCTAssertEqual(f.defaults.data(forKey: "nativeTrayChoices.v1"), choices)
    }

    @MainActor
    func testFailedCleanupPreservesRecoveryAndAllowsExplicitRetryWithoutLaunchingHelper() async throws {
        let f = try Fixture()
        defer { f.dispose() }
        f.system.managedBundles = [f.bundle]
        f.system.allowed[f.bundle] = false
        f.system.beforeRestore = { throw MenuBarAccessError.rejected }
        let choices = f.defaults.data(forKey: "nativeTrayChoices.v1")
        let canTerminate = await f.model.prepareForTermination(commitRelaunch: {
            XCTFail("Failed restoration must not start a relaunch helper")
            return true
        })
        XCTAssertFalse(canTerminate)
        XCTAssertFalse(f.model.isRecoveringPositions)
        XCTAssertNotNil(f.model.positionRecoveryMessage)
        XCTAssertTrue(f.system.managedBundles.contains(f.bundle))
        XCTAssertFalse(f.model.trayPlacementSelectionAllowed)
        f.system.beforeRestore = nil
        f.model.retryPositionRecovery()
        await f.model.waitForTestingOperations()
        XCTAssertEqual(f.system.restoredBundles, [f.bundle])
        XCTAssertNil(f.model.positionRecoveryMessage)
        XCTAssertTrue(f.model.trayPlacementSelectionAllowed)
        XCTAssertFalse(f.model.isRefreshing)
        XCTAssertEqual(f.defaults.data(forKey: "nativeTrayChoices.v1"), choices)
    }

    @MainActor
    func testRefusedRelaunchAfterCleanupLeavesRefreshAndTrayUsable() async throws {
        let f = try Fixture()
        defer { f.dispose() }
        f.model.settingsVisible = true
        f.system.managedBundles = [f.bundle]
        f.system.allowed[f.bundle] = false
        var attempted = false
        let canTerminate = await f.model.prepareForTermination(commitRelaunch: {
            XCTAssertEqual(f.system.restoredBundles, [f.bundle])
            attempted = true
            return false
        })
        XCTAssertTrue(attempted)
        XCTAssertFalse(canTerminate)
        XCTAssertFalse(f.model.isRecoveringPositions)
        XCTAssertNil(f.model.positionRecoveryMessage)
        XCTAssertTrue(f.model.trayPlacementSelectionAllowed)
        await f.model.waitForTestingOperations()
        var scanned = false
        f.system.beforeScan = { scanned = true }
        await f.refresh()
        XCTAssertTrue(scanned)
        XCTAssertNil(f.model.operationStartedAt)
        f.model.toggleVisibility()
        XCTAssertTrue(f.model.isPanelPresented)
    }

    @MainActor
    func testFreshObservationClearsFailureAndRetainsTheSavedChoice() async throws {
        let f = try Fixture()
        defer { f.dispose() }
        await f.refresh()
        XCTAssertTrue(try XCTUnwrap(f.model.managementItems.first).isAwaitingDiscovery)
        f.system.ownerReadFailures = []
        f.system.snapshots = [MenuBarItemSnapshot(id: "session:recovered", processIdentifier: f.owner.pid,
            name: "Fixture", ownerName: "Fixture", bundleIdentifier: f.bundle,
            frame: CGRect(x: 0, y: 0, width: 24, height: 24), hasReliableGeometry: true,
            canMove: true, detail: "", persistentIdentity: false, ownIdentifier: nil)]
        f.system.identities["session:recovered"] = ObservedItemGroupHistory.Identity(
            id: "session:recovered", pid: f.owner.pid, bundleIdentifier: f.bundle, launchTime: f.owner.launchTime)
        await f.refresh()
        let row = try XCTUnwrap(f.model.managementItems.first)
        XCTAssertFalse(row.isAwaitingDiscovery)
        XCTAssertFalse(f.model.trayDiscoveryConnectionFailed(id: row.id))
        XCTAssertEqual(row.group, .collapsible)
    }

    @MainActor
    func testOldProbeCannotAuthorizeOrSuppressANewFailureEpisodeForTheSameProcess() async throws {
        for oldResult in [true, false] {
            let f = try Fixture()
            defer { f.dispose() }
            let failures = f.system.ownerReadFailures
            var probes = 0
            var handoffs = 0
            f.system.probeFreshMenuBarClient = { owner in
                XCTAssertEqual(owner.pid, f.owner.pid)
                XCTAssertEqual(owner.launchTime, f.owner.launchTime)
                probes += 1
                guard probes == 1 else { return true }
                // Keep the first probe in flight across a successful read and
                // one new denial. Waiting for all operations would await this probe.
                for denied in [false, true] {
                    f.system.ownerReadFailures = denied ? failures : []
                    f.model.refreshMenuItems()
                    XCTAssertTrue(f.model.isRefreshing)
                    let deadline = ContinuousClock.now + .seconds(5)
                    while f.model.isRefreshing, ContinuousClock.now < deadline { await Task.yield() }
                    XCTAssertFalse(f.model.isRefreshing)
                    XCTAssertEqual(f.model.trayPlacementOutstandingCount, denied ? 1 : 0)
                }
                return oldResult
            }
            f.model.onReconnectMenuBarClient = { _, _ in handoffs += 1; return true }
            for _ in 0..<3 { await f.refresh() }
            XCTAssertEqual(probes, 1)
            XCTAssertEqual(handoffs, 0)
            XCTAssertNil(f.defaults.string(forKey: "menuBarClientRecoveryBoot.v1"))
            await f.refresh()
            XCTAssertEqual(probes, 1)
            XCTAssertEqual(handoffs, 0)
            await f.refresh()
            XCTAssertEqual(probes, 2)
            XCTAssertEqual(handoffs, 1)
            XCTAssertFalse(f.model.isReconnectingMenuBarClient)
        }
    }

    @MainActor
    func testDiscoveryResumingDuringTheProbePreventsAnUnnecessaryRelaunch() async throws {
        let f = try Fixture()
        defer { f.dispose() }
        f.system.probeFreshMenuBarClient = { _ in
            f.system.ownerReadFailures = []
            f.system.snapshots = [MenuBarItemSnapshot(id: "session:late", processIdentifier: f.owner.pid,
                name: "Fixture", ownerName: "Fixture", bundleIdentifier: f.bundle,
                frame: CGRect(x: 0, y: 0, width: 24, height: 24), hasReliableGeometry: true,
                canMove: true, detail: "", persistentIdentity: false, ownIdentifier: nil)]
            f.system.identities["session:late"] = ObservedItemGroupHistory.Identity(id: "session:late",
                pid: f.owner.pid, bundleIdentifier: f.bundle, launchTime: f.owner.launchTime)
            f.model.refreshMenuItems()
            return true
        }
        f.model.onReconnectMenuBarClient = { _, _ in XCTFail("A new scan already has the icon"); return true }
        for _ in 0..<3 { await f.refresh() }
        XCTAssertFalse(try XCTUnwrap(f.model.managementItems.first).isAwaitingDiscovery)
    }

    @MainActor
    private struct Fixture {
        let bundle = "org.example.DelayedInputMethod"
        let owner: MenuBarOwner
        let system: MenuTidyTestEnvironment
        let model: MenuTidyModel
        let defaults: UserDefaults
        let suite: String

        init(deniedOwnerCount: Int = 1) throws {
            suite = "dev.hdh.MenuTidy.tests.client-recovery.\(UUID().uuidString)"
            defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defaults.set(true, forKey: "hasCompletedSetup")
            for key in ["startupApplyPending", "periodicApplyPending", "shortcutEnabled", "autoCollapse"] {
                defaults.set(false, forKey: key)
            }
            owner = MenuBarOwner(pid: 10001, bundleIdentifier: bundle, name: "Fixture", launchTime: 100)
            system = MenuTidyTestEnvironment()
            system.uptime = 100
            var choices: [String: ItemVisibility] = [:]
            for index in 0..<deniedOwnerCount {
                let id = index == 0 ? "owner" : "owner-\(index)"
                let app = index == 0 ? bundle : "\(bundle)\(index)"
                let process = index == 0 ? owner : MenuBarOwner(pid: owner.pid + Int32(index),
                    bundleIdentifier: app, name: "Fixture \(index)", launchTime: owner.launchTime + Double(index))
                system.runningBundles.insert(app)
                system.identities[id] = .init(id: id, pid: process.pid, bundleIdentifier: app, launchTime: process.launchTime)
                system.ownerReadFailures.append(.init(owner: process, error: AXError.apiDisabled.rawValue))
                choices[app] = index.isMultiple(of: 2) ? .collapsible : .alwaysHidden
            }
            defaults.set(try JSONEncoder().encode(NativeTrayChoices(existing: choices)), forKey: "nativeTrayChoices.v1")
            model = MenuTidyModel(testing: system, defaults: defaults)
        }

        func addDeniedSiblingWithLowerPID() {
            let sibling = MenuBarOwner(pid: owner.pid - 1, bundleIdentifier: bundle,
                                       name: "Sibling", launchTime: owner.launchTime - 1)
            system.identities["sibling"] = .init(id: "sibling", pid: sibling.pid,
                bundleIdentifier: bundle, launchTime: sibling.launchTime)
            system.ownerReadFailures.append(.init(owner: sibling, error: AXError.apiDisabled.rawValue))
        }

        func refresh() async {
            model.refreshMenuItems()
            await model.waitForTestingOperations()
        }

        func dispose() {
            system.beforeRestore = nil
            system.beforeScan = nil
            system.ownerTrustAllowsProbe = { _ in true }
            system.probeFreshMenuBarClient = nil
            system.recheckDeniedOwner = { _ in .stillDenied }
            model.onReconnectMenuBarClient = nil
            model.stop()
            defaults.removePersistentDomain(forName: suite)
        }
    }
}
