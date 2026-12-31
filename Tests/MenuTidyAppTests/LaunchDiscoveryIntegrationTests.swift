import ApplicationServices
import Foundation
import MenuTidyCore
import XCTest
@testable import MenuTidy

final class LaunchDiscoveryIntegrationTests: XCTestCase {
    @MainActor
    func testShortLivedHelpersCannotRevealOrRescanAnObservedHiddenOwner() async throws {
        let f = try Fixture(); defer { f.dispose() }
        f.system.nativeAssessmentAuthoritative = true
        f.system.snapshots = [f.snapshot]
        f.model.noteRunningApplications([f.owner])
        f.model.refreshMenuItems()
        await f.model.waitForTestingOperations()
        XCTAssertEqual(f.model.desiredNativeAssessmentBundles, [f.bundle])

        var scans = 0
        f.system.beforeScan = { scans += 1 }
        for epoch in 0..<30 {
            let start = 100 + Double(epoch) * 2
            f.system.uptime = start
            let helper = MenuBarOwner(pid: 10002, bundleIdentifier: f.bundle, name: "Helper",
                launchTime: start)
            f.register(helper, id: "helper")
            f.model.noteRunningApplications([f.owner, helper])
            try await f.fire(start + 1)
            XCTAssertEqual(f.model.desiredNativeAssessmentBundles, [f.bundle])
            f.system.identities.removeValue(forKey: "helper")
            f.model.noteRunningApplications([f.owner])
            if f.system.maintenanceTimer != nil { try await f.fire(start + 2) }
        }
        XCTAssertEqual(scans, 0)
        XCTAssertNil(f.system.maintenanceTimer)
        XCTAssertEqual(f.model.panelItems.map(\.id), [f.snapshot.id])
        XCTAssertTrue(f.system.restoredBundles.isEmpty)
    }

    @MainActor
    func testSurvivingSiblingIconIsDiscoveredAndItsExitIsPrompt() async throws {
        let f = try Fixture(); defer { f.dispose() }
        f.system.nativeAssessmentAuthoritative = true
        f.system.snapshots = [f.snapshot]
        f.model.noteRunningApplications([f.owner])
        f.model.refreshMenuItems()
        await f.model.waitForTestingOperations()

        let sibling = MenuBarOwner(pid: 10002, bundleIdentifier: f.bundle, name: "Fixture", launchTime: 100)
        let icon = f.snapshot(for: sibling, id: "session:second")
        f.register(sibling, id: icon.id)
        f.system.snapshots.append(icon)
        var refreshes = 0
        f.system.beforeScan = { [weak model = f.model] in
            if model?.isRefreshing == true { refreshes += 1 }
        }
        f.model.noteRunningApplications([f.owner, sibling])
        try await f.fire(101)
        XCTAssertEqual(refreshes, 0)
        try await f.fire(105)
        XCTAssertEqual(refreshes, 1)
        XCTAssertTrue(f.model.items.contains { $0.id == icon.id && $0.isAvailable })
        XCTAssertEqual(f.model.desiredNativeAssessmentBundles, [f.bundle])
        XCTAssertNil(f.system.maintenanceTimer)

        f.system.snapshots = [f.snapshot]
        f.system.identities.removeValue(forKey: icon.id)
        f.model.noteRunningApplications([f.owner])
        try await f.fire(106)
        XCTAssertEqual(refreshes, 2)
        XCTAssertFalse(f.model.items.contains { $0.id == icon.id && $0.isAvailable })
        XCTAssertEqual(f.model.desiredNativeAssessmentBundles, [f.bundle])
        XCTAssertNil(f.system.maintenanceTimer)
    }

    @MainActor
    func testMissingOwnerAndConcurrentHelperArrivalCannotRevealSavedBundle() async throws {
        let f = try Fixture(); defer { f.dispose() }
        f.system.nativeAssessmentAuthoritative = true
        f.system.snapshots = [f.snapshot]
        f.model.noteRunningApplications([f.owner])
        f.model.refreshMenuItems()
        await f.model.waitForTestingOperations()

        let helper = MenuBarOwner(pid: 10002, bundleIdentifier: f.bundle, name: "Helper", launchTime: 101)
        f.register(helper, id: "helper")
        // Workspace drops the icon owner for one update, with no exit evidence.
        f.model.noteRunningApplications([helper])
        XCTAssertEqual(f.model.desiredNativeAssessmentBundles, [f.bundle])
        try await f.fire(101)
        XCTAssertEqual(f.model.desiredNativeAssessmentBundles, [f.bundle])
        f.system.identities.removeValue(forKey: "helper")
        f.model.noteRunningApplications([f.owner])
        try await f.fire(102)
        XCTAssertEqual(f.model.desiredNativeAssessmentBundles, [f.bundle])
        XCTAssertEqual(f.model.panelItems.map(\.id), [f.snapshot.id])
        XCTAssertTrue(f.system.restoredBundles.isEmpty)
        XCTAssertNil(f.system.maintenanceTimer)
    }

    @MainActor
    func testSameHiddenOwnerReturningAfterWorkspaceAndAXLossNeverOpensDiscoveryReveal() async throws {
        let f = try Fixture(); defer { f.dispose() }
        let original = try await f.loseObservedOwner()
        let writes = f.system.visibilityBatches
        XCTAssertTrue(f.system.restoredBundles.isEmpty)
        f.system.identities[original.id] = original
        f.model.noteRunningApplications([f.owner])
        XCTAssertEqual(f.model.desiredNativeAssessmentBundles, [f.bundle])
        try await f.fire(102)
        XCTAssertEqual(f.model.desiredNativeAssessmentBundles, [f.bundle])
        XCTAssertTrue(f.model.managementItems.isEmpty)
        XCTAssertTrue(f.model.panelItems.isEmpty)

        f.system.snapshots = [f.snapshot]
        try await f.fire(104)
        XCTAssertEqual(f.model.panelItems.map(\.id), [f.snapshot.id])
        XCTAssertFalse(try XCTUnwrap(f.model.panelItems.first).isPending)
        XCTAssertEqual(f.model.desiredNativeAssessmentBundles, [f.bundle])
        XCTAssertEqual(f.system.visibilityBatches, writes)
        XCTAssertTrue(f.system.restoredBundles.isEmpty)
        XCTAssertNil(f.system.maintenanceTimer)
    }

    @MainActor
    func testWorkspaceAndAXLossCannotRetryOrRebindARejectedOwner() async throws {
        let f = try Fixture(); defer { f.dispose() }
        f.system.beforeVisibilityRead = { throw MenuBarAccessError.rejected }
        let original = try await f.loseObservedOwner()
        let writes = f.system.visibilityBatches
        XCTAssertNotNil(f.model.trayPlacementFailure(id: original.id))
        f.system.beforeVisibilityRead = nil
        f.system.identities[original.id] = original
        f.system.snapshots = [f.snapshot]
        f.model.noteRunningApplications([f.owner])
        XCTAssertEqual(f.model.desiredNativeAssessmentBundles, [f.bundle])
        try await f.fire(102)
        XCTAssertEqual(f.system.visibilityBatches, writes)
        XCTAssertNotNil(f.model.trayPlacementFailure(id: original.id))
        XCTAssertTrue(try XCTUnwrap(f.model.managementItems.first).isPending)
        XCTAssertNil(f.system.maintenanceTimer)
    }

    @MainActor
    func testReplacementAfterWorkspaceAndAXLossStillGetsPromptDiscovery() async throws {
        for reusedPID in [true, false] {
            let f = try Fixture(); defer { f.dispose() }
            let original = try await f.loseObservedOwner()
            if !reusedPID { f.system.endedOwners = [original] }
            let replacement = MenuBarOwner(pid: reusedPID ? f.owner.pid : 10002,
                bundleIdentifier: f.bundle, name: "Fixture", launchTime: 101)
            let icon = f.snapshot(for: replacement, id: "session:replacement")
            f.register(replacement, id: icon.id)
            f.model.noteRunningApplications([replacement])
            XCTAssertTrue(f.model.desiredNativeAssessmentBundles.isEmpty)
            f.system.snapshots = [icon]
            try await f.fire(102)
            XCTAssertEqual(f.model.panelItems.map(\.id), [icon.id])
            XCTAssertFalse(try XCTUnwrap(f.model.panelItems.first).isPending)
            XCTAssertEqual(f.system.restoredBundles, [f.bundle])
            XCTAssertEqual(f.model.desiredNativeAssessmentBundles, [f.bundle])
            XCTAssertNil(f.system.maintenanceTimer)
        }
    }

    @MainActor
    func testObservedOwnerReplacementGetsFastRetriesEvenWhenLifetimesOverlap() async throws {
        for (overlap, reusedPID) in [(false, true), (false, false), (true, false)] {
            let f = try Fixture(); defer { f.dispose() }
            f.system.nativeAssessmentAuthoritative = true
            f.system.snapshots = [f.snapshot]
            f.model.noteRunningApplications([f.owner])
            f.model.refreshMenuItems()
            await f.model.waitForTestingOperations()

            let next = MenuBarOwner(pid: reusedPID ? f.owner.pid : 10002, bundleIdentifier: f.bundle,
                name: "Fixture", launchTime: 101)
            let icon = f.snapshot(for: next, id: "session:replacement")
            var scans = 0
            f.system.beforeScan = { [weak model = f.model] in
                if model?.isRefreshing == true { scans += 1 }
            }
            f.system.uptime = 101
            if overlap {
                f.register(next, id: icon.id)
                f.model.noteRunningApplications([f.owner, next])
                XCTAssertEqual(f.model.desiredNativeAssessmentBundles, [f.bundle])
            }
            f.system.snapshots = []
            let old = try XCTUnwrap(f.system.identities.removeValue(forKey: f.snapshot.id))
            if reusedPID { f.model.noteRunningApplications([]) }
            else { f.system.endedOwners = [old] }
            f.register(next, id: icon.id)
            f.model.noteRunningApplications([next])
            XCTAssertTrue(f.model.desiredNativeAssessmentBundles.isEmpty)
            try await f.fire(102)
            XCTAssertEqual(scans, 1)
            XCTAssertTrue(f.model.panelItems.isEmpty)
            f.system.snapshots = [icon]
            try await f.fire(104)
            XCTAssertEqual(scans, 2)
            XCTAssertEqual(f.model.panelItems.map(\.id), [icon.id])
            XCTAssertEqual(f.model.desiredNativeAssessmentBundles, [f.bundle])
            XCTAssertNil(f.system.maintenanceTimer)
        }
    }

    @MainActor
    func testSavedRelaunchGetsDiscoveryWindowUntilNewItemIsObserved() async throws {
        let f = try Fixture(); defer { f.dispose() }
        f.system.nativeAssessmentAuthoritative = true
        f.model.noteRunningApplications([])
        f.model.noteRunningApplications([f.owner])
        XCTAssertTrue(f.model.desiredNativeAssessmentBundles.isEmpty)
        try await f.fire(101)
        XCTAssertTrue(f.model.desiredNativeAssessmentBundles.isEmpty)
        f.system.snapshots = [f.snapshot]
        try await f.fire(103)
        XCTAssertEqual(f.model.desiredNativeAssessmentBundles, [f.bundle])
    }

    @MainActor
    func testPanelRevealDoesNotRemovePersistedBundleFromRehideIntent() throws {
        let f = try Fixture(); defer { f.dispose() }
        f.system.nativeAssessmentAuthoritative = true
        f.system.revealedBundles = [f.bundle]
        f.model.noteApplicationLaunch(f.owner)
        XCTAssertEqual(f.model.desiredNativeAssessmentBundles, [f.bundle])
        XCTAssertTrue(f.model.hiddenApplicationDiscoveryBundles.isEmpty)
    }

    @MainActor
    func testShortLivedUnconfiguredProcessesCancelDiscoveryWithoutScanning() async throws {
        let f = try Fixture(); defer { f.dispose() }
        var scans = 0
        f.system.beforeScan = { scans += 1 }
        f.model.noteRunningApplications([])
        for iteration in 0..<12 {
            let start = 100 + Double(iteration) * 2
            let helper = MenuBarOwner(pid: 20001, bundleIdentifier: "org.example.Helper",
                name: "Helper", launchTime: start)
            f.system.uptime = start
            f.model.noteRunningApplications([helper])
            f.model.noteRunningApplications([helper])
            try await f.fire(start + 1)
            f.model.noteRunningApplications([])
            XCTAssertNil(f.system.maintenanceTimer)
        }
        XCTAssertEqual(scans, 0)
        XCTAssertTrue(f.system.visibilityBatches.isEmpty)
    }

    @MainActor
    func testUnconfiguredLaunchStillFindsAnIconAndRemovesItOnExit() async throws {
        let f = try Fixture(); defer { f.dispose() }
        let helper = MenuBarOwner(pid: 20001, bundleIdentifier: "org.example.New",
            name: "New", launchTime: 100)
        let icon = MenuBarItemSnapshot(id: "session:unconfigured", processIdentifier: helper.pid,
            name: helper.name, ownerName: helper.name, bundleIdentifier: helper.bundleIdentifier,
            frame: CGRect(x: 400, y: 0, width: 24, height: 24), hasReliableGeometry: true,
            canMove: true, detail: "", persistentIdentity: false, ownIdentifier: nil)
        f.system.identities = [icon.id: ObservedItemGroupHistory.Identity(id: icon.id,
            pid: helper.pid, bundleIdentifier: helper.bundleIdentifier, launchTime: helper.launchTime)]
        f.system.snapshots = [icon]
        var scans = 0
        f.system.beforeScan = { scans += 1 }
        f.model.noteRunningApplications([])
        f.model.noteRunningApplications([helper])
        try await f.fire(105)
        XCTAssertEqual(scans, 1)
        XCTAssertTrue(f.model.items.contains { $0.id == icon.id && $0.isAvailable })
        XCTAssertNil(f.system.maintenanceTimer)
        f.system.identities.removeAll()
        f.system.snapshots = []
        f.model.noteRunningApplications([])
        try await f.fire(106)
        XCTAssertEqual(scans, 2)
        XCTAssertFalse(f.model.items.contains { $0.id == icon.id && $0.isAvailable })
        XCTAssertNil(f.system.maintenanceTimer)
    }

    @MainActor
    func testSavedOwnerLaunchBypassesUnconfiguredProcessCooldown() async throws {
        let f = try Fixture(); defer { f.dispose() }
        let helper = MenuBarOwner(pid: 20001, bundleIdentifier: "org.example.Helper",
            name: "Helper", launchTime: 100)
        f.system.identities["helper"] = ObservedItemGroupHistory.Identity(id: "helper",
            pid: helper.pid, bundleIdentifier: helper.bundleIdentifier, launchTime: helper.launchTime)
        var refreshes = 0
        f.system.beforeScan = { [weak model = f.model] in
            if model?.isRefreshing == true { refreshes += 1 }
        }
        f.model.noteRunningApplications([])
        f.model.noteRunningApplications([helper])
        try await f.fire(105)
        XCTAssertEqual(refreshes, 1)
        try await f.fire(115)
        XCTAssertEqual(refreshes, 1)
        f.model.noteRunningApplications([helper, f.owner])
        f.system.snapshots = [f.snapshot]
        try await f.fire(116)
        XCTAssertEqual(refreshes, 2)
        XCTAssertEqual(f.model.panelItems.map(\.id), [f.snapshot.id])
        f.model.noteRunningApplications([f.owner])
        XCTAssertNil(f.system.maintenanceTimer)
    }

    @MainActor
    func testUnconfiguredLaunchDuringScanRetainsItsOwnDeadline() async throws {
        let f = try Fixture(); defer { f.dispose() }
        let helper = MenuBarOwner(pid: 20001, bundleIdentifier: "org.example.Helper",
            name: "Helper", launchTime: 100)
        f.system.identities.removeAll()
        f.model.noteRunningApplications([])
        var scans = 0
        f.system.beforeScan = { [weak model = f.model] in
            scans += 1
            if scans == 1 { model?.noteRunningApplications([helper]) }
        }
        f.model.refreshMenuItems()
        await f.model.waitForTestingOperations()
        f.system.identities["helper"] = ObservedItemGroupHistory.Identity(id: "helper",
            pid: helper.pid, bundleIdentifier: helper.bundleIdentifier, launchTime: helper.launchTime)
        try await f.fire(101)
        XCTAssertEqual(scans, 1)
        try await f.fire(105)
        XCTAssertEqual(scans, 2)
    }

    @MainActor
    func testMembershipChangeDiscoversWithoutLaunchNotification() async throws {
        let f = try Fixture(); defer { f.dispose() }
        f.model.noteRunningApplications([])
        f.model.noteRunningApplications([f.owner])
        f.system.snapshots = [f.snapshot]
        try await f.fire(101)
        XCTAssertEqual(f.model.panelItems.count, 1)
        XCTAssertNil(f.system.maintenanceTimer)
        XCTAssertEqual(f.system.panelPressCount, 0)
    }

    @MainActor
    func testUnchangedMembershipDoesNotRearmExhaustedRetries() async throws {
        let f = try Fixture(); defer { f.dispose() }
        f.model.noteRunningApplications([])
        f.model.noteRunningApplications([f.owner])
        for time in [101.0, 103, 107, 115] { try await f.fire(time) }
        XCTAssertNotNil(f.system.maintenanceTimer)
        f.model.noteRunningApplications([f.owner])
        XCTAssertNotNil(f.system.maintenanceTimer)
    }

    @MainActor
    func testMembershipRelaunchGetsFreshRetriesAfterExhaustion() async throws {
        let f = try Fixture(); defer { f.dispose() }
        f.model.noteRunningApplications([])
        f.model.noteRunningApplications([f.owner])
        for time in [101.0, 103, 107, 115] { try await f.fire(time) }
        let replacement = MenuBarOwner(pid: 10002, bundleIdentifier: f.bundle, name: "Fixture", launchTime: 200)
        f.system.identities["session:new-status"] = ObservedItemGroupHistory.Identity(id: "session:new-status",
            pid: replacement.pid, bundleIdentifier: f.bundle, launchTime: replacement.launchTime)
        f.system.uptime = 200
        f.model.noteRunningApplications([replacement])
        var scans = 0
        f.system.beforeScan = { scans += 1 }
        try await f.fire(201)
        XCTAssertEqual(scans, 1)
        XCTAssertNotNil(f.system.maintenanceTimer)
    }

    @MainActor
    func testInitialMembershipDoesNotStartLaunchRetries() throws {
        let f = try Fixture(); defer { f.dispose() }
        f.model.noteRunningApplications([f.owner])
        XCTAssertNil(f.system.maintenanceTimer)
    }

    @MainActor
    func testDelayedHiddenStatusItemReconnectsWithoutManualRefreshOrRestart() async throws {
        let f = try Fixture(); defer { f.dispose() }
        let originalChoice = f.defaults.data(forKey: "nativeTrayChoices.v1")
        var scans = 0
        f.system.beforeScan = { scans += 1 }
        f.model.noteApplicationLaunch(f.owner)
        try await f.fire(101)
        XCTAssertEqual(scans, 1)
        XCTAssertFalse(f.model.items.contains { $0.isAvailable })
        XCTAssertNotNil(f.system.maintenanceTimer)

        f.system.snapshots = [f.snapshot]
        try await f.fire(103)
        XCTAssertTrue(f.model.items.contains { $0.isAvailable && $0.group == .collapsible && !$0.isPending })
        XCTAssertEqual(f.model.panelItems.count, 1)
        XCTAssertEqual(f.model.hiddenApplicationDiscoveryBundles, [f.bundle])
        XCTAssertEqual(f.defaults.data(forKey: "nativeTrayChoices.v1"), originalChoice)
        XCTAssertEqual(f.system.panelPressCount, 0)
        XCTAssertTrue(f.system.revealedBundles.isEmpty)
        XCTAssertNil(f.model.positionRecoveryMessage)
        XCTAssertNil(f.system.maintenanceTimer, "Successful discovery must stop the launch retry timer")
    }

    @MainActor
    func testApplicationWithoutAStatusItemStopsRetryingAfterExit() async throws {
        let f = try Fixture(); defer { f.dispose() }
        var scans = 0
        f.system.beforeScan = { scans += 1 }
        f.model.noteApplicationLaunch(f.owner)
        f.model.noteRunningApplications([f.owner])
        for time in [101.0, 103, 107, 115] { try await f.fire(time) }
        XCTAssertEqual(scans, 4)
        XCTAssertNotNil(f.system.maintenanceTimer)
        XCTAssertTrue(f.system.visibilityBatches.isEmpty)
        XCTAssertTrue(f.system.hiddenBundles.isEmpty)

        try await f.fire(130)
        XCTAssertEqual(scans, 5)
        XCTAssertNotNil(f.system.maintenanceTimer)

        f.system.identities.removeAll()
        f.system.runningBundles = []
        f.model.noteRunningApplications([])
        XCTAssertNotNil(f.system.maintenanceTimer, "Application exit also schedules one membership refresh")
        try await f.fire(135)
        XCTAssertEqual(scans, 6, "Application exit may perform one membership refresh, then must stop retrying")
        XCTAssertNil(f.system.maintenanceTimer)
    }

    @MainActor
    func testRunningApplicationWithoutAnIconKeepsOnlyAnOfflineRecordAndItsChoice() async throws {
        for group in ItemVisibility.allCases {
            let f = try Fixture(group: group); defer { f.dispose() }
            f.system.runningBundles = [f.bundle]
            f.system.ownerReadFailures = [MenuBarOwnerReadFailure(owner: f.owner, error: AXError.noValue.rawValue)]
            let choice = f.defaults.data(forKey: "nativeTrayChoices.v1")
            f.model.onReconnectMenuBarClient = { _, _ in
                XCTFail("Ordinary icon absence must not restart Menu Tidy")
                return true
            }
            f.model.refreshMenuItems()
            await f.model.waitForTestingOperations()

            XCTAssertTrue(f.model.managementItems.isEmpty, "A running process alone is not a current menu bar icon")
            let row = try XCTUnwrap(f.model.items.first)
            XCTAssertFalse(row.isAvailable)
            XCTAssertTrue(row.isAwaitingDiscovery)
            XCTAssertFalse(row.isPending)
            XCTAssertFalse(row.canMove)
            XCTAssertEqual(row.group, group)
            XCTAssertFalse(f.model.trayDiscoveryConnectionFailed(id: row.id))
            XCTAssertFalse(f.model.trayItemNeedsAttention(row))
            XCTAssertNil(f.model.trayPlacementMessage(id: row.id))
            XCTAssertEqual(f.model.trayPlacementOutstandingCount, 0)
            XCTAssertEqual(f.model.trayPendingApplicationCount, 0)
            XCTAssertEqual(f.model.trayRetryCount, 0)
            XCTAssertTrue(f.model.panelItems.isEmpty)

            f.model.applyPendingTrayPlacements()
            f.model.retryFailedTrayPlacements()
            await f.model.waitForTestingOperations()
            XCTAssertTrue(f.system.visibilityBatches.isEmpty)
            XCTAssertTrue(f.system.hiddenBundles.isEmpty)
            XCTAssertTrue(f.system.revealedBundles.isEmpty)
            XCTAssertEqual(f.defaults.data(forKey: "nativeTrayChoices.v1"), choice)
        }
    }

    @MainActor
    func testDisablingAnObservedIconRemovesItUntilTheSameProcessCreatesItAgain() async throws {
        for group in ItemVisibility.allCases {
            let f = try Fixture(group: group); defer { f.dispose() }
            f.system.runningBundles = [f.bundle]
            f.system.snapshots = [f.snapshot]
            f.model.refreshMenuItems()
            await f.model.waitForTestingOperations()
            XCTAssertEqual(f.model.managementItems.count, 1)
            let choice = f.defaults.data(forKey: "nativeTrayChoices.v1")
            let writes = f.system.hiddenBundles.count

            f.system.snapshots = []
            f.model.refreshMenuItems()
            await f.model.waitForTestingOperations()

            XCTAssertTrue(f.model.managementItems.isEmpty)
            XCTAssertTrue(f.model.panelItems.isEmpty)
            XCTAssertEqual(f.model.items.count, 1)
            let saved = try XCTUnwrap(f.model.items.first)
            XCTAssertFalse(saved.isAvailable)
            XCTAssertTrue(saved.isAwaitingDiscovery)
            XCTAssertEqual(saved.group, group)
            XCTAssertEqual(f.model.trayPlacementOutstandingCount, 0)
            XCTAssertEqual(f.model.trayPendingApplicationCount, 0)
            XCTAssertEqual(f.model.trayRetryCount, 0)
            XCTAssertEqual(f.system.hiddenBundles.count, writes)
            XCTAssertEqual(f.defaults.data(forKey: "nativeTrayChoices.v1"), choice)

            f.system.snapshots = [f.snapshot]
            try await f.fire(160)
            let returned = try XCTUnwrap(f.model.managementItems.first)
            XCTAssertEqual(f.model.items.count, 1)
            XCTAssertFalse(returned.isAwaitingDiscovery)
            XCTAssertEqual(returned.group, group)
            XCTAssertFalse(returned.isPending)
            XCTAssertEqual(f.defaults.data(forKey: "nativeTrayChoices.v1"), choice)
            XCTAssertNil(f.system.maintenanceTimer)
        }
    }

    @MainActor
    func testFailedConnectionDoesNotRetryWhenTheSameIconDisappearsAndReturns() async throws {
        for initiallyConfirmed in [false, true] {
            let f = try Fixture(); defer { f.dispose() }
            f.system.runningBundles = [f.bundle]
            f.system.snapshots = [f.snapshot]
            if initiallyConfirmed {
                f.model.refreshMenuItems()
                await f.model.waitForTestingOperations()
                XCTAssertFalse(try XCTUnwrap(f.model.managementItems.first).isPending)
            }
            f.system.beforeVisibilityRead = { throw MenuBarAccessError.rejected }
            if initiallyConfirmed {
                // Lose the earlier hidden state so applying the same choice
                // performs verification instead of accepting existing proof.
                f.system.allowed[f.bundle] = true
                f.model.refreshMenuItems()
                await f.model.waitForTestingOperations()
                f.model.requestTrayPlacement(id: f.snapshot.id, group: .collapsible)
            } else {
                f.model.refreshMenuItems()
            }
            await f.model.waitForTestingOperations()
            XCTAssertNotNil(f.model.trayPlacementFailure(id: f.snapshot.id))
            let writes = f.system.hiddenBundles.count
            f.system.beforeVisibilityRead = nil
            f.system.snapshots = []
            f.model.refreshMenuItems()
            await f.model.waitForTestingOperations()
            XCTAssertTrue(f.model.managementItems.isEmpty)

            f.system.snapshots = [f.snapshot]
            try await f.fire(160)
            XCTAssertEqual(f.system.hiddenBundles.count, writes, "Disappearance must not reset a failed connection's retry policy")
            XCTAssertNotNil(f.model.trayPlacementFailure(id: f.snapshot.id))
            XCTAssertTrue(try XCTUnwrap(f.model.managementItems.first).isPending)
        }
    }

    @MainActor
    func testAbsentRunningApplicationDoesNotDuplicateOldRulesAndCanBeForgotten() async throws {
        let rules = ["item:old-a", "item:old-b"].map {
            ItemRule(id: $0, name: "Fixture", bundleIdentifier: "org.example.DelayedStatus", visibility: .collapsible)
        }
        let f = try Fixture(group: .alwaysHidden, rules: rules); defer { f.dispose() }
        f.system.runningBundles = [f.bundle]
        let savedRules = f.defaults.data(forKey: "itemRules.v1")
        f.model.refreshMenuItems()
        await f.model.waitForTestingOperations()

        XCTAssertTrue(f.model.managementItems.isEmpty)
        XCTAssertEqual(f.model.items.count, 1, "One application choice must not appear again for each old source rule")
        let saved = try XCTUnwrap(f.model.items.first)
        XCTAssertFalse(saved.isAvailable)
        XCTAssertEqual(saved.group, .alwaysHidden)
        XCTAssertEqual(f.defaults.data(forKey: "itemRules.v1"), savedRules, "Moving the row must not delete saved rules")
        XCTAssertTrue(f.model.forgetItemAffectsApplication(id: saved.id))
        XCTAssertTrue(f.model.canForgetItem(id: saved.id))

        f.model.forgetItem(id: saved.id)
        XCTAssertTrue(f.model.items.isEmpty)
        XCTAssertNil(try JSONDecoder().decode(NativeTrayChoices.self,
            from: XCTUnwrap(f.defaults.data(forKey: "nativeTrayChoices.v1"))).group(bundle: f.bundle))
        XCTAssertTrue(try JSONDecoder().decode(ItemRuleBook.self,
            from: XCTUnwrap(f.defaults.data(forKey: "itemRules.v1"))).rules.isEmpty)
    }

    @MainActor
    func testIconEnabledInTheSameProcessReconnectsAfterTheLaunchWindow() async throws {
        let f = try Fixture(); defer { f.dispose() }
        f.system.runningBundles = [f.bundle]
        f.system.allowed[f.bundle] = true
        let choice = f.defaults.data(forKey: "nativeTrayChoices.v1")
        var scans = 0
        f.system.beforeScan = { scans += 1 }
        f.model.noteApplicationLaunch(f.owner)
        for time in [101.0, 103, 107, 115, 130] { try await f.fire(time) }
        XCTAssertTrue(f.model.managementItems.isEmpty)
        XCTAssertFalse(try XCTUnwrap(f.model.items.first).isAvailable)
        XCTAssertEqual(f.model.trayPlacementOutstandingCount, 0)
        XCTAssertEqual(scans, 5)
        try await f.fire(189)
        XCTAssertEqual(scans, 5, "An absent icon must not create frequent discovery scans")

        f.system.snapshots = [f.snapshot]
        try await f.fire(190)
        let row = try XCTUnwrap(f.model.managementItems.first)
        XCTAssertFalse(row.isAwaitingDiscovery)
        XCTAssertFalse(row.isPending)
        XCTAssertEqual(row.group, .collapsible)
        XCTAssertEqual(f.model.panelItems.count, 1)
        XCTAssertEqual(f.system.hiddenBundles, [f.bundle], "The re-enabled icon must receive its saved category")
        XCTAssertEqual(f.model.trayPlacementOutstandingCount, 0)
        XCTAssertNil(f.system.maintenanceTimer)
        XCTAssertEqual(f.defaults.data(forKey: "nativeTrayChoices.v1"), choice)
        XCTAssertEqual(f.system.panelPressCount, 0)
    }

    @MainActor
    func testSavedAbsentIconGetsPassiveDiscoveryWithoutALaunchNotification() async throws {
        let f = try Fixture(); defer { f.dispose() }
        f.system.runningBundles = [f.bundle]
        f.model.noteRunningApplications([f.owner])
        f.model.refreshMenuItems()
        await f.model.waitForTestingOperations()
        XCTAssertEqual(f.model.trayPlacementOutstandingCount, 0)
        XCTAssertNotNil(f.system.maintenanceTimer)
        f.system.snapshots = [f.snapshot]
        try await f.fire(160)
        XCTAssertEqual(f.model.panelItems.count, 1)
        XCTAssertNil(f.system.maintenanceTimer)
    }

    @MainActor
    func testLaunchDiscoveryWaitsForAnActiveNativeOperation() async throws {
        let f = try Fixture(); defer { f.dispose() }
        f.model.beginPanelItemOperation(id: "other", progress: "Opening")
        f.model.noteApplicationLaunch(f.owner)
        XCTAssertNil(f.system.maintenanceTimer)
        f.system.uptime = 104
        f.model.finishPanelItemOperation()
        f.system.snapshots = [f.snapshot]
        try await f.fire(105)
        XCTAssertEqual(f.model.panelItems.count, 1)
        XCTAssertNil(f.model.positionRecoveryMessage)
    }

    @MainActor
    func testPreferenceBackendOnlyIncludesCurrentlyManagedHiddenApplicationsOutsideStartup() throws {
        let f = try Fixture(); defer { f.dispose() }
        XCTAssertEqual(f.model.hiddenApplicationDiscoveryBundles, [f.bundle])
        f.system.allowed[f.bundle] = true
        XCTAssertTrue(f.model.hiddenApplicationDiscoveryBundles.isEmpty)
        f.system.allowed[f.bundle] = false
        f.system.managedBundles = []
        XCTAssertTrue(f.model.hiddenApplicationDiscoveryBundles.isEmpty)
    }

    @MainActor
    func testNativeAssessmentDiscoveryExcludesVisibleAndTemporarilyRevealedApplications() throws {
        let visible = try Fixture(group: .visible)
        defer { visible.dispose() }
        visible.system.nativeAssessmentAuthoritative = true
        visible.system.managedBundles = []
        XCTAssertTrue(visible.model.hiddenApplicationDiscoveryBundles.isEmpty)

        let revealed = try Fixture()
        defer { revealed.dispose() }
        revealed.system.nativeAssessmentAuthoritative = true
        revealed.system.allowed[revealed.bundle] = true
        revealed.system.revealedBundles = [revealed.bundle]
        XCTAssertTrue(revealed.model.hiddenApplicationDiscoveryBundles.isEmpty)
    }

    @MainActor
    func testNativeAssessmentRecoveryRetryRediscoversAnOffBandIcon() async throws {
        let fixture = try Fixture()
        defer {
            fixture.system.beforeScan = nil
            fixture.dispose()
        }
        fixture.system.nativeAssessmentAuthoritative = true
        fixture.system.runningBundles = [fixture.bundle]
        fixture.system.snapshots = [fixture.snapshot]
        let savedChoice = fixture.defaults.data(forKey: "nativeTrayChoices.v1")
        fixture.model.refreshMenuItems()
        await fixture.model.waitForTestingOperations()
        XCTAssertEqual(fixture.model.panelItems.map(\.id), [fixture.snapshot.id])

        fixture.system.beforeScan = {
            let admitsOffBandIcon = HiddenApplicationInventoryPolicy.accepts(isApplicationExtras: true,
                depth: 1, role: "AXMenuBarItem", ownerPID: fixture.owner.pid, rootPID: fixture.owner.pid,
                launchTime: fixture.owner.launchTime, bundleIdentifier: fixture.bundle,
                hiddenApplicationBundles: fixture.model.hiddenApplicationDiscoveryBundles)
            fixture.system.snapshots = admitsOffBandIcon ? [fixture.snapshot] : []
        }
        fixture.model.retryPositionRecovery()
        await fixture.model.waitForTestingOperations()

        XCTAssertTrue(fixture.system.managedBundles.isEmpty)
        XCTAssertEqual(fixture.system.restoredBundles, [fixture.bundle])
        XCTAssertEqual(fixture.model.panelItems.map(\.id), [fixture.snapshot.id])
        XCTAssertEqual(fixture.model.panelItems.first?.group, .collapsible)
        XCTAssertEqual(fixture.defaults.data(forKey: "nativeTrayChoices.v1"), savedChoice)
        XCTAssertEqual(fixture.system.panelPressCount, 0)
        XCTAssertNil(fixture.model.positionRecoveryMessage)
    }

    @MainActor
    func testDisplayChangesDiscardTheInFlightScanAndCoalesceDiscovery() async throws {
        let fixture = try Fixture()
        defer {
            fixture.system.beforeScan = nil
            fixture.dispose()
        }
        fixture.system.snapshots = [fixture.snapshot]
        fixture.model.refreshMenuItems()
        await fixture.model.waitForTestingOperations()
        XCTAssertEqual(fixture.model.panelItems.map(\.id), [fixture.snapshot.id])

        var scans = 0
        fixture.system.snapshots = []
        fixture.system.beforeScan = {
            scans += 1
            guard scans == 1 else { return }
            fixture.system.uptime = 101
            fixture.model.screenLayoutDidChange()
            fixture.system.uptime = 101.5
            fixture.model.screenLayoutDidChange()
        }
        fixture.model.refreshMenuItems()
        await fixture.model.waitForTestingOperations()
        XCTAssertEqual(fixture.model.panelItems.map(\.id), [fixture.snapshot.id])
        XCTAssertEqual(scans, 1)

        fixture.system.snapshots = [fixture.snapshot]
        try await fixture.fire(102)
        XCTAssertEqual(scans, 1)
        try await fixture.fire(102.5)
        XCTAssertEqual(scans, 2)
        XCTAssertEqual(fixture.model.panelItems.map(\.id), [fixture.snapshot.id])
        XCTAssertNil(fixture.system.maintenanceTimer)
    }

    @MainActor
    func testDisplayRecoveryWaitsForRefreshStartedByPermissionCheckBeforeReleasingAssessment() async throws {
        let f = try Fixture(); defer { f.dispose() }
        f.system.nativeAssessmentAuthoritative = true
        f.system.runningBundles = [f.bundle]
        f.system.snapshots = [f.snapshot]
        f.model.screenLayoutDidChange()
        f.system.onNextPermissionCheck = {
            XCTAssertFalse(f.model.panelInteractionBusy)
            f.model.refreshMenuItems()
            XCTAssertTrue(f.model.isRefreshing)
        }
        try await f.fire(101)
        XCTAssertNil(f.system.onNextPermissionCheck)
        XCTAssertEqual(f.system.displayAssessmentReleases, 0)
        try await f.fire(101.99)
        XCTAssertEqual(f.system.displayAssessmentReleases, 0)
        try await f.fire(102)
        XCTAssertEqual(f.system.displayAssessmentReleases, 1)
        XCTAssertEqual(f.system.displayAssessmentRefreshes, 1)
        XCTAssertEqual(f.model.panelItems.map(\.id), [f.snapshot.id])
        try await f.drainDisplayAssessmentReassertions()
        XCTAssertNil(f.system.maintenanceTimer)
    }

    @MainActor
    func testDisplayChangeReleasesNativeAssessmentAndReconnectsRediscoveredIcons() async throws {
        let fixture = try Fixture()
        defer { fixture.dispose() }
        fixture.system.nativeAssessmentAuthoritative = true
        fixture.system.runningBundles = [fixture.bundle]
        fixture.system.snapshots = [fixture.snapshot]
        fixture.model.refreshMenuItems()
        await fixture.model.waitForTestingOperations()
        XCTAssertEqual(fixture.model.panelItems.map(\.id), [fixture.snapshot.id])

        fixture.model.screenLayoutDidChange()
        try await fixture.fire(102)
        XCTAssertEqual(fixture.system.displayAssessmentReleases, 1)
        XCTAssertEqual(fixture.system.displayAssessmentRefreshes, 1)
        XCTAssertEqual(fixture.model.panelItems.map(\.id), [fixture.snapshot.id])
        XCTAssertFalse(try XCTUnwrap(fixture.model.managementItems.first).isPending)
        XCTAssertNotNil(fixture.system.maintenanceTimer)
        try await fixture.drainDisplayAssessmentReassertions()
        XCTAssertNil(fixture.system.maintenanceTimer)
    }

    @MainActor
    func testDisplayChangeRetriesWhenMenuBarInventoryArrivesLate() async throws {
        let fixture = try Fixture()
        defer {
            fixture.system.beforeScan = nil
            fixture.dispose()
        }
        fixture.system.nativeAssessmentAuthoritative = true
        fixture.system.runningBundles = [fixture.bundle]
        fixture.model.screenLayoutDidChange()
        try await fixture.fire(102)
        XCTAssertNil(fixture.model.panelItems.first)
        XCTAssertTrue(fixture.system.managedBundles.isEmpty)

        fixture.system.snapshots = [fixture.snapshot]
        try await fixture.fire(104)
        XCTAssertEqual(fixture.system.displayAssessmentReleases, 1)
        XCTAssertEqual(fixture.system.displayAssessmentRefreshes, 1)
        XCTAssertEqual(fixture.model.panelItems.map(\.id), [fixture.snapshot.id])
        XCTAssertFalse(try XCTUnwrap(fixture.model.managementItems.first).isPending)
        XCTAssertNotNil(fixture.system.maintenanceTimer)
        try await fixture.drainDisplayAssessmentReassertions()
        XCTAssertNil(fixture.system.maintenanceTimer)
    }

    @MainActor
    func testDisplayChangeRetriesAFailedRediscoveryWithoutPublishingStaleRows() async throws {
        let fixture = try Fixture()
        defer {
            fixture.system.beforeScan = nil
            fixture.dispose()
        }
        fixture.system.nativeAssessmentAuthoritative = true
        fixture.system.runningBundles = [fixture.bundle]
        fixture.model.screenLayoutDidChange()
        var scans = 0
        fixture.system.beforeScan = {
            scans += 1
            if scans == 1 { throw MenuBarAccessError.scanTimedOut(scannedOwners: 0, totalOwners: 0, elapsed: 0) }
        }
        try await fixture.fire(102)
        XCTAssertTrue(fixture.model.managementItems.isEmpty)
        try await fixture.fire(104)
        fixture.system.snapshots = [fixture.snapshot]
        try await fixture.fire(109)
        XCTAssertEqual(fixture.system.displayAssessmentReleases, 1)
        XCTAssertEqual(fixture.model.panelItems.map(\.id), [fixture.snapshot.id])
        XCTAssertFalse(try XCTUnwrap(fixture.model.managementItems.first).isPending)
        XCTAssertNotNil(fixture.system.maintenanceTimer)
        try await fixture.drainDisplayAssessmentReassertions()
        XCTAssertNil(fixture.system.maintenanceTimer)
    }

    @MainActor
    func testRepeatedFailedDisplayScansCannotLeaveTheAssessmentReleased() async throws {
        let f = try Fixture(); defer { f.dispose() }
        f.system.nativeAssessmentAuthoritative = true
        f.system.runningBundles = [f.bundle]
        f.system.snapshots = [f.snapshot]
        f.model.refreshMenuItems()
        await f.model.waitForTestingOperations()
        f.system.beforeScan = { throw MenuBarAccessError.scanTimedOut(scannedOwners: 0, totalOwners: 1, elapsed: 1) }
        f.model.screenLayoutDidChange()
        for now in [102.0, 104, 109, 121] { try await f.fire(now) }
        XCTAssertEqual(f.system.displayAssessmentReleases, 1)
        XCTAssertEqual(f.system.displayAssessmentRefreshes, 1)
        XCTAssertEqual(f.system.allowed[f.bundle], false)
        XCTAssertEqual(f.model.desiredNativeAssessmentBundles, [f.bundle])
        f.system.beforeScan = nil
        try await f.drainDisplayAssessmentReassertions()
        XCTAssertNil(f.system.maintenanceTimer)
    }

    @MainActor
    func testRepeatedDisplayChangesReleaseAndRebuildOnce() async throws {
        let fixture = try Fixture()
        defer { fixture.dispose() }
        fixture.system.nativeAssessmentAuthoritative = true
        fixture.system.runningBundles = [fixture.bundle]
        fixture.system.snapshots = [fixture.snapshot]
        fixture.model.screenLayoutDidChange()
        fixture.system.uptime = 101
        fixture.model.screenLayoutDidChange()
        try await fixture.fire(102)
        XCTAssertEqual(fixture.system.displayAssessmentReleases, 1)
        XCTAssertEqual(fixture.system.displayAssessmentRefreshes, 1)
        XCTAssertNotNil(fixture.system.maintenanceTimer)
        try await fixture.drainDisplayAssessmentReassertions()
        XCTAssertNil(fixture.system.maintenanceTimer)
    }

    @MainActor
    func testPendingDisplayReassertionCannotRehideAfterAccessIsRevoked() async throws {
        let fixture = try Fixture()
        defer { fixture.dispose() }
        fixture.system.nativeAssessmentAuthoritative = true
        fixture.system.runningBundles = [fixture.bundle]
        fixture.system.snapshots = [fixture.snapshot]
        fixture.model.screenLayoutDidChange()
        try await fixture.fire(102)
        XCTAssertEqual(fixture.system.displayAssessmentRefreshes, 1)

        fixture.system.accessibilityGranted = false
        fixture.model.refreshPermissions()
        let accepted = await fixture.model.prepareForTermination(commitRelaunch: { false })
        XCTAssertFalse(accepted)
        XCTAssertFalse(fixture.model.accessibilityGranted)
        XCTAssertTrue(fixture.system.managedBundles.isEmpty)
        try await fixture.drainDisplayAssessmentReassertions()
        XCTAssertEqual(fixture.system.displayAssessmentRefreshes, 1)
        XCTAssertTrue(fixture.system.managedBundles.isEmpty)
        XCTAssertNil(fixture.system.maintenanceTimer)

        fixture.system.accessibilityGranted = true
        fixture.model.refreshPermissions()
        fixture.model.screenLayoutDidChange()
        try await fixture.fire(fixture.system.uptime + 2)
        XCTAssertEqual(fixture.system.displayAssessmentRefreshes, 2)
        XCTAssertEqual(fixture.system.managedBundles, [fixture.bundle])
    }

    @MainActor
    func testDisplayChangeReassertsAfterAssessmentIsInvalidatedAfterScan() async throws {
        let fixture = try Fixture()
        defer { fixture.dispose() }
        fixture.system.nativeAssessmentAuthoritative = true
        fixture.system.runningBundles = [fixture.bundle]
        fixture.system.snapshots = [fixture.snapshot]

        fixture.model.screenLayoutDidChange()
        try await fixture.fire(102)
        XCTAssertEqual(fixture.system.displayAssessmentRefreshes, 1)
        XCTAssertEqual(fixture.system.managedBundles, [fixture.bundle])
        XCTAssertEqual(fixture.system.allowed[fixture.bundle], false)

        fixture.system.displayAssessmentReleased = true
        fixture.system.managedBundles.removeAll()
        fixture.system.allowed[fixture.bundle] = true
        try await fixture.fire(200)

        XCTAssertEqual(fixture.system.displayAssessmentRefreshes, 2)
        XCTAssertEqual(fixture.system.managedBundles, [fixture.bundle])
        XCTAssertEqual(fixture.system.allowed[fixture.bundle], false)
    }

    @MainActor
    private struct Fixture {
        let bundle = "org.example.DelayedStatus"
        let system: MenuTidyTestEnvironment
        let model: MenuTidyModel
        let defaults: UserDefaults
        let suite: String

        var owner: MenuBarOwner { MenuBarOwner(pid: 10001, bundleIdentifier: bundle, name: "Fixture", launchTime: 100) }
        var snapshot: MenuBarItemSnapshot { snapshot(for: owner, id: "session:new-status") }

        func register(_ owner: MenuBarOwner, id: String) {
            system.identities[id] = ObservedItemGroupHistory.Identity(id: id, pid: owner.pid,
                bundleIdentifier: owner.bundleIdentifier, launchTime: owner.launchTime)
        }

        func snapshot(for owner: MenuBarOwner, id: String) -> MenuBarItemSnapshot {
            MenuBarItemSnapshot(id: id, processIdentifier: owner.pid,
                name: "Fixture", ownerName: "Fixture", bundleIdentifier: bundle,
                frame: CGRect(x: -1, y: 1068, width: 34, height: 24), hasReliableGeometry: false,
                canMove: true, detail: "", persistentIdentity: false, ownIdentifier: nil,
                presentationIdentity: .application(bundle: bundle))
        }

        init(group: ItemVisibility = .collapsible, rules: [ItemRule] = []) throws {
            suite = "dev.hdh.MenuTidy.tests.launch-discovery.\(UUID().uuidString)"
            defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            for key in ["startupApplyPending", "periodicApplyPending", "autoCollapse", "shortcutEnabled"] {
                defaults.set(false, forKey: key)
            }
            defaults.set(true, forKey: "hasCompletedSetup")
            defaults.set(try JSONEncoder().encode(NativeTrayChoices(existing: [bundle: group])),
                forKey: "nativeTrayChoices.v1")
            if !rules.isEmpty {
                defaults.set(try JSONEncoder().encode(ItemRuleBook(rules: Dictionary(uniqueKeysWithValues: rules.map { ($0.id, $0) }))),
                    forKey: "itemRules.v1")
            }
            system = MenuTidyTestEnvironment()
            system.uptime = 100
            system.managedBundles = [bundle]
            system.allowed[bundle] = false
            system.identities["session:new-status"] = ObservedItemGroupHistory.Identity(id: "session:new-status",
                pid: 10001, bundleIdentifier: bundle, launchTime: 100)
            model = MenuTidyModel(testing: system, defaults: defaults)
        }

        func fire(_ time: TimeInterval) async throws {
            system.uptime = time
            try XCTUnwrap(system.maintenanceTimer).fire()
            await model.waitForTestingOperations()
        }

        func loseObservedOwner() async throws -> ObservedItemGroupHistory.Identity {
            system.nativeAssessmentAuthoritative = true
            system.snapshots = [snapshot]
            model.noteRunningApplications([owner])
            model.refreshMenuItems()
            await model.waitForTestingOperations()
            XCTAssertEqual(model.panelItems.map(\.id), [snapshot.id])
            let original = try XCTUnwrap(system.identities.removeValue(forKey: snapshot.id))
            system.snapshots = []
            model.noteRunningApplications([])
            try await fire(101)
            XCTAssertEqual(model.desiredNativeAssessmentBundles, [bundle])
            XCTAssertTrue(model.managementItems.isEmpty)
            XCTAssertTrue(model.panelItems.isEmpty)
            XCTAssertFalse(model.items.contains { $0.isAvailable || $0.canMove })
            return original
        }

        func drainDisplayAssessmentReassertions() async throws {
            var time = max(system.uptime + 100, 200)
            for _ in 0..<4 {
                guard system.maintenanceTimer != nil else { return }
                try await fire(time)
                time += 100
            }
        }

        func dispose() {
            model.stop()
            defaults.removePersistentDomain(forName: suite)
        }
    }
}
