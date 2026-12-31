import Foundation
import MenuTidyCore
import XCTest
@testable import MenuTidy

/// Check the assessment during the recovery read. A correct final category
/// alone would miss a release followed by an immediate re-hide.
@MainActor
final class StartupAssessmentContinuityTests: XCTestCase {
    func testDisplayChangeDuringTargetedRetryDoesNotStartAnotherGlobalRelease() async throws {
        let f = try Fixture(includeLate: true)
        defer { f.dispose() }
        await f.scan()
        try await f.fire(at: 110)
        f.system.uptime = 110.5
        f.model.screenLayoutDidChange()
        try await f.fire(at: 111.75)
        XCTAssertEqual(f.hiddenDuringRefresh, [[f.known]])
        XCTAssertEqual(f.model.desiredNativeAssessmentBundles, [f.known])
        f.showLateIcon()
        try await f.fire(at: 113)
        f.assertRecoveredBoth()
    }

    func testStartupScansWithoutReleasingAnInventoriedOwnerWithEitherApplySetting() async throws {
        for applyPending in [true, false] {
            let f = try Fixture(applyPending: applyPending)
            defer { f.dispose() }
            await f.scan()
            // Hiding can remove the AX source even before the first batch
            // confirms its rule. This exact owner is still running.
            f.system.snapshots = []
            try await f.fire(at: 109.99)
            XCTAssertTrue(f.hiddenDuringRefresh.isEmpty)
            try await f.fire(at: 110)
            XCTAssertEqual(f.hiddenDuringRefresh, [[f.known]])
            f.assertKnownStayedHidden()
            XCTAssertTrue(f.completed)
            XCTAssertEqual(f.model.trayPlacementOutstandingCount, 0)
            let row = try XCTUnwrap(f.model.managementItems.first)
            XCTAssertEqual(row.bundleIdentifier, f.known)
            XCTAssertEqual(row.group, .collapsible)
            XCTAssertFalse(row.isPending)
            XCTAssertNil(f.system.maintenanceTimer)
        }
    }

    func testOnlyMissingApplicationIsReleasedAndReconnectedWhenItsIconArrives() async throws {
        let f = try Fixture(includeLate: true)
        defer { f.dispose() }
        await f.scan()
        try await f.fire(at: 110)
        XCTAssertEqual(f.hiddenDuringRefresh, [[f.known]])
        XCTAssertEqual(f.model.desiredNativeAssessmentBundles, [f.known])
        XCTAssertTrue(f.system.allowed[f.late] ?? true)
        XCTAssertFalse(f.completed)
        f.showLateIcon()
        try await f.fire(at: 113)
        XCTAssertEqual(f.hiddenDuringRefresh, [[f.known], [f.known]])
        f.assertRecoveredBoth()
    }

    func testCachedInventoryCannotClearRepeatedDenialsOrSuppressTheIndependentProbe() async throws {
        let f = try Fixture(includeLate: true, applyPending: false)
        defer { f.dispose() }
        f.showLateIcon()
        await f.scan()
        let owner = try f.denyPreviouslyObservedIcon()
        var probes: [MenuBarClientRecoveryPolicy.Owner] = []
        var rechecks: [MenuBarClientRecoveryPolicy.Owner] = []
        f.system.probeFreshMenuBarClient = { probes.append($0); return true }
        f.system.recheckDeniedOwner = { rechecks.append($0); return .unconfirmed }
        f.model.onReconnectMenuBarClient = { _, _ in XCTFail("Unconfirmed recheck cannot relaunch"); return false }

        // A normal read loses a previously inventoried owner before startup
        // recovery. Its stale row is not proof of a healthy connection.
        f.system.uptime = 104
        f.model.refreshMenuItems()
        await f.model.waitForTestingOperations()
        try await f.fire(at: 110)
        XCTAssertEqual(f.hiddenDuringRefresh.last, [f.known])
        XCTAssertEqual(f.model.desiredNativeAssessmentBundles, [f.known])
        XCTAssertEqual(f.system.allowed[f.late], true)
        XCTAssertFalse(f.completed)
        try await f.fire(at: 113)
        XCTAssertTrue(probes.isEmpty)
        try await f.fire(at: 119)
        XCTAssertTrue(f.completed)
        // The first safe opportunity can follow the healthy peer's own
        // placement. More denials must not create a loop of fresh clients.
        for _ in 0..<3 {
            f.model.refreshMenuItems()
            await f.model.waitForTestingOperations()
        }
        f.assertKnownStayedHidden()
        XCTAssertEqual(probes, [owner])
        XCTAssertEqual(rechecks, [owner])
        XCTAssertNil(f.defaults.string(forKey: "menuBarClientRecoveryBoot.v1"))
        let row = try XCTUnwrap(f.model.managementItems.first { $0.bundleIdentifier == f.late })
        XCTAssertTrue(row.isAwaitingDiscovery)
        XCTAssertTrue(f.model.trayDiscoveryConnectionFailed(id: row.id))
        XCTAssertEqual(f.model.trayPlacementGroup(id: row.id), .alwaysHidden)
        let data = try XCTUnwrap(f.defaults.data(forKey: "nativeTrayChoices.v1"))
        let saved = try JSONDecoder().decode(NativeTrayChoices.self, from: data)
        XCTAssertEqual(saved.choices, [f.known: .collapsible, f.late: .alwaysHidden])
    }

    func testFirstDenialDuringStartupReadReleasesOnlyThatBundleUntilSameOwnerReturns() async throws {
        let f = try Fixture(includeLate: true)
        defer { f.dispose() }
        f.showLateIcon()
        await f.scan()
        let owner = try f.denyPreviouslyObservedIcon()
        f.system.probeFreshMenuBarClient = { _ in XCTFail("The same owner recovered during startup"); return false }

        // At the start of this scan both bundles still have valid inventory.
        try await f.fire(at: 110)
        XCTAssertEqual(f.hiddenDuringRefresh, [[f.known, f.late]])
        XCTAssertFalse(f.completed)
        XCTAssertEqual(f.model.desiredNativeAssessmentBundles, [f.known])
        XCTAssertEqual(f.system.allowed[f.late], true)
        f.system.ownerReadFailures = []
        f.showLateIcon()
        try await f.fire(at: 113)
        XCTAssertEqual(f.hiddenDuringRefresh.last, [f.known])
        f.assertRecoveredBoth()
        let row = try XCTUnwrap(f.model.managementItems.first { $0.bundleIdentifier == owner.bundleIdentifier })
        XCTAssertFalse(row.isAwaitingDiscovery)
        XCTAssertFalse(f.model.trayDiscoveryConnectionFailed(id: row.id))
    }

    func testPersistentDiscoveryOnlyKeepsTheMissingApplicationVisible() async throws {
        let f = try Fixture(includeLate: true, applyPending: false)
        defer { f.dispose() }
        await f.scan()
        for time in [110.0, 113, 119] { try await f.fire(at: time) }
        XCTAssertTrue(f.completed)
        XCTAssertEqual(f.model.desiredNativeAssessmentBundles, [f.known])
        XCTAssertTrue(f.system.allowed[f.late] ?? true)
        XCTAssertFalse(f.model.managementItems.contains { $0.bundleIdentifier == f.late })
        try await f.fire(at: 160)
        let attempts = f.hiddenDuringRefresh.count
        XCTAssertEqual(attempts, 4)
        f.showLateIcon()
        try await f.fire(at: 219)
        XCTAssertEqual(f.hiddenDuringRefresh.count, attempts)
        try await f.fire(at: 220)
        XCTAssertEqual(f.hiddenDuringRefresh.count, attempts + 1)
        f.assertRecoveredBoth()
    }

    func testFailedStartupScanRetriesWithoutReleasingTheHealthyOwner() async throws {
        let f = try Fixture()
        defer { f.dispose() }
        await f.scan()
        f.failNextRefresh = true
        try await f.fire(at: 110)
        XCTAssertFalse(f.completed)
        XCTAssertTrue(f.system.visibilityBatches.isEmpty)
        try await f.fire(at: 111.99)
        XCTAssertEqual(f.hiddenDuringRefresh, [[f.known]])
        try await f.fire(at: 112)
        XCTAssertEqual(f.hiddenDuringRefresh, [[f.known], [f.known]])
        f.assertKnownStayedHidden()
        XCTAssertTrue(f.completed)
        XCTAssertEqual(f.model.trayPlacementOutstandingCount, 0)
        XCTAssertNil(f.system.maintenanceTimer)
    }

    func testUnscannedInitialRowAndReusedPIDCannotProveContinuity() async throws {
        for replaced in [false, true] {
            let f = try Fixture()
            defer { f.dispose() }
            if replaced {
                await f.scan()
                f.system.identities[f.known] = .init(id: f.known, pid: 10001,
                    bundleIdentifier: f.known, launchTime: 101)
            }
            f.system.snapshots = []
            try await f.fire(at: 110)
            XCTAssertEqual(f.hiddenDuringRefresh, [[]])
            XCTAssertEqual(f.system.restoredBundles, [f.known])
            XCTAssertTrue(f.system.allowed[f.known] ?? true)
            XCTAssertTrue(f.model.desiredNativeAssessmentBundles.isEmpty)
            XCTAssertFalse(f.completed)
            XCTAssertNotNil(f.system.maintenanceTimer)
        }
    }

    @MainActor
    private final class Fixture {
        let known = "org.example.StartupKnown"
        let late = "org.example.StartupLate"
        let system = MenuTidyTestEnvironment()
        let model: MenuTidyModel
        let suite: String
        let defaults: UserDefaults
        var hiddenDuringRefresh: [Set<String>] = []
        var failNextRefresh = false
        var completed: Bool { defaults.string(forKey: "nativeStartupEnvironment.v1") != nil }

        init(includeLate: Bool = false, applyPending: Bool = true) throws {
            let suite = "dev.hdh.MenuTidy.tests.startup-continuity.\(UUID().uuidString)"
            self.suite = suite
            defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defaults.set(true, forKey: "hasCompletedSetup")
            defaults.set(applyPending, forKey: "startupApplyPending")
            for key in ["periodicApplyPending", "shortcutEnabled", "autoCollapse"] {
                defaults.set(false, forKey: key)
            }
            var choices = NativeTrayChoices(existing: [known: .collapsible])
            if includeLate {
                choices.set(bundle: late, group: .alwaysHidden)
                system.identities[late] = .init(id: late, pid: 10002, bundleIdentifier: late, launchTime: 100)
            }
            defaults.set(try JSONEncoder().encode(choices), forKey: "nativeTrayChoices.v1")
            system.uptime = 100
            system.nativeStartupRecoveryEnabled = true
            system.nativeAssessmentAuthoritative = true
            system.runningBundles = choices.hiddenBundles
            system.managedBundles = choices.hiddenBundles
            for bundle in system.managedBundles { system.allowed[bundle] = false }
            system.identities[known] = .init(id: known, pid: 10001, bundleIdentifier: known, launchTime: 100)
            system.snapshots = [Self.icon(known, pid: 10001)]
            model = MenuTidyModel(testing: system, defaults: defaults)
            system.beforeScan = { [weak self] in
                guard let self, self.model.isRefreshing else { return }
                self.hiddenDuringRefresh.append(self.system.managedBundles.filter { self.system.allowed[$0] == false })
                if self.failNextRefresh {
                    self.failNextRefresh = false
                    throw MenuBarAccessError.rejected
                }
            }
        }

        private static func icon(_ bundle: String, pid: Int32) -> MenuBarItemSnapshot {
            MenuBarItemSnapshot(id: bundle, processIdentifier: pid, name: "Fixture", ownerName: "Fixture",
                bundleIdentifier: bundle, frame: CGRect(x: 0, y: 0, width: 22, height: 22),
                hasReliableGeometry: true, canMove: true, detail: "", persistentIdentity: false, ownIdentifier: nil)
        }

        func showLateIcon() { system.snapshots.append(Self.icon(late, pid: 10002)) }

        func denyPreviouslyObservedIcon() throws -> MenuBarClientRecoveryPolicy.Owner {
            let row = try XCTUnwrap(model.managementItems.first { $0.bundleIdentifier == late })
            XCTAssertFalse(row.isAwaitingDiscovery)
            let identity = try XCTUnwrap(system.identities[late])
            let owner = MenuBarOwner(pid: identity.pid, bundleIdentifier: late, name: "Fixture",
                launchTime: identity.launchTime)
            system.snapshots.removeAll { $0.bundleIdentifier == late }
            system.ownerReadFailures = [.init(owner: owner, error: MenuBarClientRecoveryPolicy.apiDisabledError)]
            return .init(pid: owner.pid, bundleIdentifier: late, launchTime: owner.launchTime)
        }

        func scan() async {
            model.refreshMenuItems()
            await model.waitForTestingOperations()
            XCTAssertEqual(hiddenDuringRefresh, [system.runningBundles])
            XCTAssertTrue(system.visibilityBatches.isEmpty)
            hiddenDuringRefresh.removeAll()
        }

        func fire(at uptime: TimeInterval) async throws {
            system.uptime = uptime
            try XCTUnwrap(system.maintenanceTimer).fire()
            await model.waitForTestingOperations()
        }

        func assertKnownStayedHidden() {
            XCTAssertEqual(system.displayAssessmentReleases, 0)
            XCTAssertFalse(system.restoredBundles.contains(known))
            XCTAssertEqual(system.allowed[known], false)
            XCTAssertTrue(hiddenDuringRefresh.allSatisfy { $0.contains(known) })
        }

        func assertRecoveredBoth() {
            assertKnownStayedHidden()
            XCTAssertTrue(completed)
            XCTAssertEqual(model.desiredNativeAssessmentBundles, [known, late])
            XCTAssertEqual(system.allowed[late], false)
            XCTAssertEqual(model.managementItems.first { $0.bundleIdentifier == late }?.group, .alwaysHidden)
            XCTAssertEqual(model.trayPlacementOutstandingCount, 0)
            XCTAssertNil(system.maintenanceTimer)
        }

        func dispose() {
            model.stop()
            defaults.removePersistentDomain(forName: suite)
        }
    }
}
