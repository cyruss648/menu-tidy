import Foundation
import MenuTidyCore
import XCTest
@testable import MenuTidy

@MainActor
final class LoginDiscoveryIntegrationTests: XCTestCase {
    func testLoginWithFifteenDisabledAppsRecoversInPlaceAfterOneIndependentCheck() async throws {
        let names = (1...14).map { "org.example.ColdLaunch\($0)" }
        let f = try Fixture(additionalSaved: names)
        defer { f.dispose() }
        for name in [f.saved] + names { f.arrive(name, at: 101) }
        let live = f.system.snapshots
        f.system.managedBundles = f.system.runningBundles
        for bundle in f.system.runningBundles { f.system.allowed[bundle] = false }
        f.system.snapshots = []
        f.system.ownerReadFailures = f.owners.map {
            .init(owner: $0, error: MenuBarClientRecoveryPolicy.apiDisabledError)
        }
        var probes = 0
        var reads = 0
        f.system.probeFreshMenuBarClient = { _ in probes += 1; return true }
        f.system.recheckDeniedOwner = { [weak f] _ in
            reads += 1
            f?.system.snapshots = live
            f?.system.ownerReadFailures = []
            return .readable
        }
        f.model.onReconnectMenuBarClient = { _, _ in XCTFail("A healthy original client must stay open"); return false }
        for now in [102.0, 104, 106, 107.99] { try await f.fire(at: now) }
        XCTAssertTrue(f.scans.isEmpty)
        XCTAssertEqual(f.model.desiredNativeAssessmentBundles.count, 15)
        for now in [108.0, 109, 110, 111, 112, 116.99] { try await f.fire(at: now) }
        XCTAssertEqual(f.refreshes, [108, 110, 112])
        XCTAssertEqual(probes, 0)
        try await f.fire(at: 117)
        await f.model.waitForTestingOperations()
        XCTAssertEqual(f.refreshes, [108, 110, 112, 117, 117])
        XCTAssertEqual(probes, 1)
        XCTAssertEqual(reads, 1)
        XCTAssertNil(f.defaults.string(forKey: "menuBarClientRecoveryBoot.v1"))
        XCTAssertEqual(f.model.managementItems.count, 15)
        XCTAssertEqual(f.system.managedBundles, f.system.runningBundles)
        XCTAssertEqual(f.model.trayPlacementOutstandingCount, 0)
        XCTAssertFalse(f.model.isReconnectingMenuBarClient)
        XCTAssertNil(f.system.maintenanceTimer)
    }

    func testRecoveryRefreshKeepsMissingOwnerRetriesAndSubsequentLaunches() async throws {
        let late = "org.example.LateIcon"
        let later = "org.example.NewProcess"
        let f = try Fixture(additionalSaved: [late, later])
        defer { f.dispose() }
        for name in [f.saved, late] { f.arrive(name, at: 101) }
        let icons = f.system.snapshots
        f.system.snapshots = []
        f.system.ownerReadFailures = [.init(owner: f.owners[0], error: MenuBarClientRecoveryPolicy.apiDisabledError)]
        var checks = 0
        f.system.probeFreshMenuBarClient = { _ in true }
        f.system.recheckDeniedOwner = { [weak f] _ in
            checks += 1
            f?.system.snapshots = [icons[0]]
            f?.system.ownerReadFailures = []
            return .readable
        }
        f.model.onReconnectMenuBarClient = { _, _ in XCTFail("Unexpected relaunch"); return false }
        for now in [108.0, 110, 112, 117] { try await f.fire(at: now) }
        await f.model.waitForTestingOperations()
        XCTAssertEqual(f.refreshes, [108, 110, 112, 117, 117])
        XCTAssertEqual(checks, 1)
        XCTAssertFalse(f.model.desiredNativeAssessmentBundles.contains(late))
        f.system.snapshots = icons
        try await f.fire(at: 118)
        XCTAssertTrue(f.system.managedBundles.contains(late))
        XCTAssertNil(f.system.maintenanceTimer)
        f.arrive(later, at: 119)
        try await f.fire(at: 120)
        XCTAssertEqual(f.refreshes, [108, 110, 112, 117, 117, 118, 120])
        XCTAssertEqual(f.system.managedBundles, f.system.runningBundles)
        XCTAssertEqual(checks, 1)
        XCTAssertNil(f.system.maintenanceTimer)
    }

    func testLaunchNotificationAheadOfWorkspaceDuringRecheckStillGetsItsOwnRead() async throws {
        let early = "org.example.NotificationFirst"
        let f = try Fixture(additionalSaved: [early])
        defer { f.dispose() }
        f.arrive(f.saved, at: 101)
        let live = f.system.snapshots
        f.system.snapshots = []
        f.system.ownerReadFailures = [.init(owner: f.owners[0], error: MenuBarClientRecoveryPolicy.apiDisabledError)]
        f.system.probeFreshMenuBarClient = { _ in true }
        f.system.recheckDeniedOwner = { [weak f] _ in
            guard let f else { return .unconfirmed }
            // didLaunch can supply a lifetime before runningApplications
            // includes it in the read requested by the recovered client.
            let arrival = MenuBarOwner(pid: 10002, bundleIdentifier: early, name: early, launchTime: 117)
            f.model.noteRunningApplications(f.owners + [arrival])
            f.system.snapshots = live
            f.system.ownerReadFailures = []
            return .readable
        }
        for now in [108.0, 110, 112, 117] { try await f.fire(at: now) }
        await f.model.waitForTestingOperations()
        XCTAssertEqual(f.refreshes, [108, 110, 112, 117, 117])
        f.arrive(early, at: 117) // Same lifetime in KVO.
        try await f.fire(at: 118)
        XCTAssertEqual(f.refreshes, [108, 110, 112, 117, 117, 118])
        XCTAssertEqual(f.system.managedBundles, f.system.runningBundles)
        XCTAssertNil(f.system.maintenanceTimer)
    }

    func testEarlyLaunchExpiresWithoutInventoryAndDoesNotKeepReusedPIDAlive() async throws {
        for reused in [false, true] {
            let f = try Fixture()
            defer { f.dispose() }
            f.system.uptime = 101
            let early = MenuBarOwner(pid: 10001, bundleIdentifier: f.saved, name: f.saved, launchTime: 101)
            f.model.noteRunningApplications([early])
            if reused {
                let other = "org.example.Replacement"
                f.system.identities[other] = .init(id: other, pid: early.pid, bundleIdentifier: other, launchTime: 105)
            }
            try await f.fire(at: 108)
            try await f.fire(at: 110)
            if !reused { try await f.fire(at: 116) }
            XCTAssertEqual(f.refreshes, reused ? [108, 110] : [108, 110, 116])
            XCTAssertNil(f.system.maintenanceTimer)
            XCTAssertTrue(f.system.managedBundles.isEmpty)
        }
    }

    func testLoginBurstDefersOnlyBackgroundOwnersAndNeverConsumesTheBacklog() async throws {
        for count in [2, 3, 15] {
            let additional = (1..<count).map { "org.example.Denied\($0)" }
            let f = try Fixture(additionalSaved: additional)
            defer { f.dispose() }
            for name in [f.saved] + additional { f.arrive(name, at: 101) }
            let denied = f.owners
            f.system.ownerReadFailures = denied.map {
                MenuBarOwnerReadFailure(owner: $0, error: MenuBarClientRecoveryPolicy.apiDisabledError)
            }
            let original = f.system.snapshots
            f.system.snapshots = []
            f.arrive("org.example.Observed", at: 102)
            try await f.fire(at: 108)
            let host = MenuBarOwner(pid: 30000, bundleIdentifier: "com.apple.MenuBarAgent", name: "Host", launchTime: 99)
            let priority = f.owners + [host]
            let background = (0..<32).map {
                MenuBarOwner(pid: Int32(40000 + $0), bundleIdentifier: "org.example.Other\($0)",
                             name: "Other", launchTime: 90)
            }
            let all = priority + background
            func selection(automatic: Bool) -> Set<Int32> {
                Set(f.model.incrementalScanOwners(from: all, discover: true, forStartupRecovery: automatic).map(\.pid))
            }
            let automatic = selection(automatic: true)
            XCTAssertTrue(Set(priority.map(\.pid)).isSubset(of: automatic))
            XCTAssertEqual(automatic.count, priority.count + (count >= 3 ? 0 : 8))
            let explicit = selection(automatic: false)
            XCTAssertEqual(explicit.count, priority.count + 8)
            f.system.ownerReadFailures = []
            f.system.snapshots += original
            f.model.refreshMenuItems()
            await f.model.waitForTestingOperations()
            XCTAssertEqual(selection(automatic: true), explicit)
        }
    }

    func testDisplayChangesDuringLoginUseFirstInventoryWithoutReleasingAssessment() async throws {
        let f = try Fixture()
        defer { f.dispose() }
        f.arrive(f.saved, at: 101)
        f.model.screenLayoutDidChange()
        try await f.fire(at: 102)
        f.model.screenLayoutDidChange()
        try await f.fire(at: 104)
        XCTAssertTrue(f.scans.isEmpty)
        try await f.fire(at: 108)
        XCTAssertEqual(f.refreshes, [108])
        XCTAssertEqual(f.system.displayAssessmentReleases, 0)
        try await f.fire(at: 110)
        XCTAssertNotNil(f.defaults.string(forKey: "nativeStartupEnvironment.v1"))
    }

    func testOpeningTrayConsumesLoginWait() async throws {
        let f = try Fixture()
        defer { f.dispose() }
        f.arrive(f.saved, at: 101)
        f.model.toggleVisibility()
        XCTAssertTrue(f.model.isPanelPresented)
        XCTAssertTrue(f.model.isRefreshing)
        await f.model.waitForTestingOperations()
        XCTAssertEqual(f.refreshes, [101])
        XCTAssertTrue(f.model.panelItems.contains { $0.bundleIdentifier == f.saved })
        f.model.closeIconPanel()
        try await f.fire(at: 108)
        XCTAssertEqual(f.refreshes, [101])
    }

    func testBriefLockDoesNotAdvanceOrExtendLoginDeadline() async throws {
        let f = try Fixture()
        defer { f.dispose() }
        f.arrive(f.saved, at: 101)
        f.model.setDesktopSessionAvailableForTesting(false)
        f.system.uptime = 102
        f.model.setDesktopSessionAvailableForTesting(true)
        try await f.fire(at: 104)
        XCTAssertTrue(f.scans.isEmpty)
        try await f.fire(at: 108)
        XCTAssertEqual(f.refreshes, [108])
    }

    func testLoginArrivalsShareFirstScanAndKeepStartupRecoveryDeadline() async throws {
        let f = try Fixture()
        defer { f.dispose() }
        f.arrive(f.saved, at: 101)
        XCTAssertEqual(f.model.desiredNativeAssessmentBundles, [f.saved])
        try await f.fire(at: 102) // First ordinary retry for a saved application.
        f.arrive("org.example.LoginSecond", at: 103)
        f.arrive("org.example.LoginThird", at: 105)
        try await f.fire(at: 107.99)
        XCTAssertTrue(f.scans.isEmpty)
        XCTAssertEqual(f.model.desiredNativeAssessmentBundles, [f.saved])

        try await f.fire(at: 108)
        XCTAssertEqual(f.refreshes, [108])
        XCTAssertEqual(Set(f.model.items.filter(\.isAvailable).compactMap(\.bundleIdentifier)), f.system.runningBundles)
        try await f.fire(at: 109.99)
        XCTAssertEqual(f.refreshes, [108])
        try await f.fire(at: 110)
        XCTAssertEqual(f.refreshes, [108, 110])
        XCTAssertNotNil(f.defaults.string(forKey: "nativeStartupEnvironment.v1"))
        XCTAssertNil(f.system.maintenanceTimer)
    }

    func testDisplayChangeJustAfterFirstReadKeepsTheStartupAssertion() async throws {
        let f = try Fixture()
        defer { f.dispose() }
        f.arrive(f.saved, at: 101)
        f.system.allowed[f.saved] = false
        f.system.managedBundles = [f.saved]
        try await f.fire(at: 108)
        f.model.screenLayoutDidChange()
        try await f.fire(at: 109)
        XCTAssertEqual(f.system.displayAssessmentReleases, 0)
        XCTAssertTrue(f.system.restoredBundles.isEmpty)
        try await f.fire(at: 110)
        XCTAssertEqual(f.system.displayAssessmentReleases, 0)
        XCTAssertTrue(f.system.restoredBundles.isEmpty)
        XCTAssertNotNil(f.defaults.string(forKey: "nativeStartupEnvironment.v1"))
    }

    func testExplicitRefreshConsumesLoginWaitAndQueuedArrivalButKeepsStartupRecovery() async throws {
        let f = try Fixture()
        defer { f.dispose() }
        f.arrive(f.saved, at: 101)
        f.system.uptime = 103
        f.model.refreshMenuItems()
        await f.model.waitForTestingOperations()
        XCTAssertEqual(f.refreshes, [103])
        XCTAssertTrue(f.model.items.contains { $0.bundleIdentifier == f.saved && $0.isAvailable })
        try await f.fire(at: 104)
        try await f.fire(at: 108)
        XCTAssertEqual(f.refreshes, [103])
        try await f.fire(at: 110)
        XCTAssertEqual(f.refreshes, [103, 110])
    }

    func testLoginDeadlineRechecksPermissionBeforeReadingAnyOwner() async throws {
        let f = try Fixture()
        defer { f.dispose() }
        f.arrive(f.saved, at: 101)
        f.system.uptime = 107
        f.system.accessibilityGranted = false
        // The cached grant is stale until the automatic read checks again.
        XCTAssertTrue(f.model.accessibilityGranted)
        try await f.fire(at: 108)
        XCTAssertFalse(f.model.accessibilityGranted)
        try await f.fire(at: 110)
        XCTAssertTrue(f.scans.isEmpty)
    }

    func testLockAndStopInvalidateTheScheduledLoginRead() async throws {
        for lock in [true, false] {
            let f = try Fixture()
            defer { f.dispose() }
            f.arrive(f.saved, at: 101)
            let pending = try XCTUnwrap(f.system.maintenanceTimer)
            f.system.uptime = 107
            if lock { f.model.setDesktopSessionAvailableForTesting(false) }
            else { f.model.stop() }
            XCTAssertFalse(pending.isValid)
            XCTAssertNil(f.system.maintenanceTimer)
            f.system.uptime = 108
            pending.fire()
            await f.model.waitForTestingOperations()
            XCTAssertTrue(f.scans.isEmpty)
        }
    }

    @MainActor
    private final class Fixture {
        let saved = "org.example.LoginSaved"
        let suite: String
        let defaults: UserDefaults
        let system = MenuTidyTestEnvironment()
        let model: MenuTidyModel
        var owners: [MenuBarOwner] = []
        var scans: [TimeInterval] = []
        var refreshes: [TimeInterval] = []

        init(additionalSaved: [String] = []) throws {
            let suite = "dev.hdh.MenuTidy.tests.login-discovery.\(UUID().uuidString)"
            self.suite = suite
            defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defaults.set(true, forKey: "hasCompletedSetup")
            for key in ["startupApplyPending", "periodicApplyPending", "shortcutEnabled", "autoCollapse"] {
                defaults.set(false, forKey: key)
            }
            var choices = NativeTrayChoices(existing: [saved: .collapsible])
            for name in additionalSaved { choices.set(bundle: name, group: .alwaysHidden) }
            defaults.set(try JSONEncoder().encode(choices), forKey: "nativeTrayChoices.v1")
            system.uptime = 100
            system.loginDiscoveryDelay = 8
            system.nativeStartupRecoveryEnabled = true
            system.nativeAssessmentAuthoritative = true
            model = MenuTidyModel(testing: system, defaults: defaults)
            model.noteRunningApplications([])
            system.beforeScan = { [weak self] in
                guard let self else { return }
                self.scans.append(self.system.uptime)
                // Classifying a newly discovered icon can also require a preflight read.
                if self.model.isRefreshing { self.refreshes.append(self.system.uptime) }
            }
        }

        func arrive(_ bundle: String, at uptime: TimeInterval) {
            system.uptime = uptime
            let pid = Int32(10001 + owners.count)
            owners.append(MenuBarOwner(pid: pid, bundleIdentifier: bundle, name: bundle, launchTime: uptime))
            system.runningBundles.insert(bundle)
            system.identities[bundle] = .init(id: bundle, pid: pid, bundleIdentifier: bundle, launchTime: uptime)
            system.snapshots.append(MenuBarItemSnapshot(id: bundle, processIdentifier: pid,
                name: bundle, ownerName: bundle, bundleIdentifier: bundle,
                frame: CGRect(x: owners.count * 24, y: 0, width: 22, height: 22),
                hasReliableGeometry: true, canMove: true, detail: "", persistentIdentity: false, ownIdentifier: nil))
            model.noteRunningApplications(owners)
        }

        func fire(at uptime: TimeInterval) async throws {
            system.uptime = uptime
            try XCTUnwrap(system.maintenanceTimer).fire()
            await model.waitForTestingOperations()
        }

        func dispose() {
            model.stop()
            defaults.removePersistentDomain(forName: suite)
        }
    }
}
