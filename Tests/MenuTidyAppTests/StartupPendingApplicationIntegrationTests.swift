import Foundation
import MenuTidyCore
import XCTest
@testable import MenuTidy

/// Drives the real maintenance Timer and batch queue with an isolated clock,
/// preferences and menu-bar backend. No login, TCC or user menu bar is touched.
final class StartupPendingApplicationIntegrationTests: XCTestCase {
    private let bundle = "org.example.StartupFixture"

    @MainActor
    func testDefaultWaitsThirtySecondsRefreshesLateIconsAndAppliesOnlyOnlineChoices() async throws {
        let lateBundle = "org.example.LateStartupFixture"
        let offlineBundle = "org.example.OfflineStartupFixture"
        let fixture = try makeFixture(choices: [bundle: .collapsible, lateBundle: .alwaysHidden,
            offlineBundle: .alwaysHidden])
        defer { fixture.dispose() }
        let (model, system) = (fixture.model, fixture.system)
        XCTAssertTrue(model.startupApplyPendingEnabled)
        var scans = 0
        system.beforeScan = { scans += 1 }

        try fireMaintenance(system, at: 129.99)
        await model.waitForTestingOperations()
        XCTAssertEqual(scans, 0)
        XCTAssertTrue(system.hiddenBundles.isEmpty)

        // The late application did not exist in the model's launch snapshot.
        addItem(to: system, id: "session:late", bundle: lateBundle, pid: 10001)
        try await finishStartupAttempt(fixture, at: 130)
        XCTAssertEqual(Set(system.hiddenBundles), [bundle, lateBundle])
        XCTAssertEqual(system.hiddenBundles.count, 2)
        XCTAssertTrue(model.items.filter(\.isAvailable).allSatisfy { !$0.isPending })
        let offline = try XCTUnwrap(model.items.first { $0.bundleIdentifier == offlineBundle })
        XCTAssertFalse(offline.isAvailable)
        XCTAssertEqual(offline.group, .alwaysHidden)
        XCTAssertNil(system.maintenanceTimer, "The one launch attempt must stop its timer")
    }

    @MainActor
    func testDelayedAttemptRetriesAnEarlyConnectionFailureForTheSameIdentity() async throws {
        let fixture = try makeFixture()
        defer { fixture.dispose() }
        let (model, system) = (fixture.model, fixture.system)
        system.beforeVisibilityRead = { throw MenuBarAccessError.rejected }
        model.refreshMenuItems()
        await model.waitForTestingOperations()
        XCTAssertNotNil(model.trayPlacementFailure(id: "session:startup"))
        XCTAssertEqual(system.hiddenBundles, [bundle])

        system.beforeVisibilityRead = nil
        try await finishStartupAttempt(fixture, at: 130)
        XCTAssertEqual(system.hiddenBundles, [bundle, bundle])
        XCTAssertNil(model.trayPlacementFailure(id: "session:startup"))
        XCTAssertFalse(try XCTUnwrap(model.items.first).isPending)
        XCTAssertNil(system.maintenanceTimer)
    }

    @MainActor
    func testBusyOperationPostponesTheAttemptUntilItFinishes() async throws {
        let fixture = try makeFixture()
        defer { fixture.dispose() }
        let (model, system) = (fixture.model, fixture.system)
        var scans = 0
        system.beforeScan = { scans += 1 }
        model.beginPanelItemOperation(id: "session:startup", progress: "Opening item")

        try fireMaintenance(system, at: 130)
        await model.waitForTestingOperations()
        XCTAssertEqual(scans, 0)
        XCTAssertTrue(system.hiddenBundles.isEmpty)
        XCTAssertNotNil(system.maintenanceTimer)

        system.uptime = 131
        model.finishPanelItemOperation()
        try await finishStartupAttempt(fixture, at: 131)
        XCTAssertEqual(system.hiddenBundles, [bundle])
        XCTAssertNil(system.maintenanceTimer)
    }

    @MainActor
    func testOpenTrayPostponesTheAttemptWithoutClosingTheTray() async throws {
        let fixture = try makeFixture()
        defer { fixture.dispose() }
        let (model, system) = (fixture.model, fixture.system)
        model.showIconPanelFromControl()
        XCTAssertTrue(model.isPanelPresented)

        try fireMaintenance(system, at: 130)
        await model.waitForTestingOperations()
        XCTAssertTrue(model.isPanelPresented)
        XCTAssertTrue(system.hiddenBundles.isEmpty)

        model.closeIconPanel()
        try await finishStartupAttempt(fixture, at: 131)
        XCTAssertEqual(system.hiddenBundles, [bundle])
        XCTAssertNil(system.maintenanceTimer)
    }

    @MainActor
    func testFailedDelayedBatchStopsAndCanStillBeRetriedManually() async throws {
        let fixture = try makeFixture()
        defer { fixture.dispose() }
        let (model, system) = (fixture.model, fixture.system)
        system.beforeVisibilityRead = { throw MenuBarAccessError.rejected }

        try await finishStartupAttempt(fixture, at: 130)
        XCTAssertEqual(system.hiddenBundles, [bundle])
        XCTAssertTrue(try XCTUnwrap(model.items.first).isPending)
        XCTAssertNotNil(model.trayPlacementFailure(id: "session:startup"))
        XCTAssertNil(system.maintenanceTimer, "A failed batch must not loop automatically")

        system.uptime = 1_000
        system.beforeVisibilityRead = nil
        // Even toggling the preference cannot repeat an already consumed launch.
        model.startupApplyPendingEnabled = false
        model.startupApplyPendingEnabled = true
        XCTAssertNil(system.maintenanceTimer)
        model.applyPendingTrayPlacements()
        await model.waitForTestingOperations()
        XCTAssertEqual(system.hiddenBundles, [bundle, bundle])
        XCTAssertFalse(try XCTUnwrap(model.items.first).isPending)
    }

    @MainActor
    func testFailedRefreshPreservesPendingRowsAndDoesNotApplyAStaleInventory() async throws {
        let fixture = try makeFixture()
        defer { fixture.dispose() }
        let (model, system) = (fixture.model, fixture.system)
        system.beforeScan = { throw MenuBarAccessError.rejected }

        try fireMaintenance(system, at: 130)
        await model.waitForTestingOperations()
        XCTAssertNotNil(model.managementError)
        XCTAssertTrue(try XCTUnwrap(model.items.first).isPending)
        XCTAssertTrue(system.hiddenBundles.isEmpty)
        XCTAssertNil(system.maintenanceTimer)
    }

    @MainActor
    func testDisablingDuringRefreshCancelsTheBatchAndPersistsAcrossLaunches() async throws {
        let fixture = try makeFixture()
        defer { fixture.dispose() }
        let (model, system) = (fixture.model, fixture.system)
        system.beforeScan = { [weak model] in model?.startupApplyPendingEnabled = false }

        try fireMaintenance(system, at: 130)
        await model.waitForTestingOperations()
        XCTAssertTrue(system.hiddenBundles.isEmpty)
        XCTAssertNil(system.maintenanceTimer)
        XCTAssertFalse(fixture.defaults.bool(forKey: "startupApplyPending"))

        let nextSystem = MenuTidyTestEnvironment()
        nextSystem.uptime = 1_000
        let relaunched = MenuTidyModel(testing: nextSystem, defaults: fixture.defaults)
        defer { relaunched.stop() }
        XCTAssertFalse(relaunched.startupApplyPendingEnabled)
        XCTAssertNil(nextSystem.maintenanceTimer)
    }

    @MainActor
    func testDisabledOrIncompleteSetupDoesNotScheduleAndStoppingCancelsTheTimer() throws {
        for configuration in [(enabled: false, completedSetup: true), (enabled: true, completedSetup: false)] {
            let fixture = try makeFixture(enabled: configuration.enabled, completedSetup: configuration.completedSetup)
            XCTAssertNil(fixture.system.maintenanceTimer)
            fixture.dispose()
        }
        let fixture = try makeFixture()
        defer { fixture.dispose() }
        let timer = try XCTUnwrap(fixture.system.maintenanceTimer)
        fixture.model.stop()
        XCTAssertFalse(timer.isValid)
        XCTAssertNil(fixture.system.maintenanceTimer)
    }

    @MainActor
    func testNativeStartupRecoveryRebindsSavedChoicesBeforeNormalStartupApply() async throws {
        let fixture = try makeFixture(nativeStartupRecovery: true)
        defer { fixture.dispose() }
        let (model, system) = (fixture.model, fixture.system)
        XCTAssertNotNil(system.maintenanceTimer)

        try fireMaintenance(system, at: 110)
        await model.waitForTestingOperations()

        XCTAssertEqual(system.hiddenBundles, [bundle])
        XCTAssertNotNil(fixture.defaults.string(forKey: "nativeStartupEnvironment.v1"))
        if Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") != nil {
            XCTAssertNotNil(fixture.defaults.string(forKey: "nativeStartupRecoveryRelease.v1"))
        }
        XCTAssertNil(system.maintenanceTimer)
    }

    @MainActor
    func testNativeStartupDiscoveryDoesNotRehideBeforeRebindCompletes() async throws {
        let fixture = try makeFixture(nativeStartupRecovery: true)
        defer { fixture.dispose() }
        fixture.system.runningBundles = [bundle]
        fixture.model.refreshMenuItems()
        await fixture.model.waitForTestingOperations()
        XCTAssertTrue(fixture.system.visibilityBatches.isEmpty,
            "Ordinary discovery must leave the startup release window open")
        XCTAssertTrue(fixture.system.hiddenBundles.isEmpty)

        try fireMaintenance(fixture.system, at: 110)
        await fixture.model.waitForTestingOperations()
        XCTAssertEqual(fixture.system.hiddenBundles, [bundle])
        XCTAssertEqual(fixture.model.trayPlacementOutstandingCount, 0)
    }

    @MainActor
    func testConfirmedIconReturningAfterStartupReleaseReconnectsInTheSameProcess() async throws {
        let fixture = try makeFixture(nativeStartupRecovery: true)
        defer { fixture.dispose() }
        fixture.system.runningBundles = [bundle]
        let choice = try JSONDecoder().decode(NativeTrayChoices.self,
            from: XCTUnwrap(fixture.defaults.data(forKey: "nativeTrayChoices.v1")))
        fixture.model.applyPendingTrayPlacements()
        await fixture.model.waitForTestingOperations()
        XCTAssertEqual(fixture.system.hiddenBundles, [bundle])
        let original = try XCTUnwrap(fixture.system.snapshots.first)
        fixture.system.snapshots = []

        try await exhaustNativeStartupRecovery(fixture, startingAt: 110)
        XCTAssertTrue(fixture.system.allowed[bundle] ?? true)
        fixture.system.snapshots = [original]
        try fireMaintenance(fixture.system, at: 220)
        await fixture.model.waitForTestingOperations()

        XCTAssertEqual(fixture.system.hiddenBundles, [bundle, bundle],
            "Releasing a confirmed assertion must not consume the later discovery attempt")
        XCTAssertEqual(fixture.model.trayPlacementOutstandingCount, 0)
        XCTAssertFalse(try XCTUnwrap(fixture.model.managementItems.first).isPending)
        XCTAssertEqual(try JSONDecoder().decode(NativeTrayChoices.self,
            from: XCTUnwrap(fixture.defaults.data(forKey: "nativeTrayChoices.v1"))), choice)
    }

    @MainActor
    func testStartupReleaseDoesNotRearmARejectedSameProcessConnection() async throws {
        let fixture = try makeFixture(enabled: false, nativeStartupRecovery: true)
        defer { fixture.dispose() }
        fixture.system.runningBundles = [bundle]
        fixture.system.beforeVisibilityRead = { throw MenuBarAccessError.rejected }
        fixture.model.applyPendingTrayPlacements()
        await fixture.model.waitForTestingOperations()
        XCTAssertNotNil(fixture.model.trayPlacementFailure(id: "session:startup"))
        let original = try XCTUnwrap(fixture.system.snapshots.first)
        fixture.system.snapshots = []
        fixture.system.beforeVisibilityRead = nil

        try await exhaustNativeStartupRecovery(fixture, startingAt: 110)
        fixture.system.snapshots = [original]
        try fireMaintenance(fixture.system, at: 220)
        await fixture.model.waitForTestingOperations()

        XCTAssertEqual(fixture.system.hiddenBundles, [bundle],
            "A failed connection still needs explicit retry or the enabled startup apply policy")
        XCTAssertTrue(try XCTUnwrap(fixture.model.managementItems.first).isPending)
        XCTAssertNotNil(fixture.model.trayPlacementFailure(id: "session:startup"))
    }

    @MainActor
    func testNativeStartupRecoveryStillScansWhenRebindFails() async throws {
        let fixture = try makeFixture(nativeStartupRecovery: true)
        defer { fixture.dispose() }
        let (model, system) = (fixture.model, fixture.system)
        var scans = 0
        system.beforeScan = { scans += 1 }
        system.managedBundles = [bundle]
        system.beforeRestore = { throw MenuBarAccessError.rejected }

        try fireMaintenance(system, at: 110)
        await model.waitForTestingOperations()

        XCTAssertGreaterThanOrEqual(scans, 1)
        XCTAssertTrue(model.items.contains { $0.bundleIdentifier == bundle })
        XCTAssertNil(fixture.defaults.string(forKey: "nativeStartupEnvironment.v1"),
            "A failed rebind must not be recorded as a completed environment recovery")
    }

    @MainActor
    func testNativeStartupRecoveryCompletesAfterAUsablePartialInventory() async throws {
        let fixture = try makeFixture(
            choices: [bundle: .collapsible, "org.example.NoStatusItem": .collapsible],
            nativeStartupRecovery: true)
        defer { fixture.dispose() }
        fixture.system.runningBundles = [bundle, "org.example.NoStatusItem"]

        try await exhaustNativeStartupRecovery(fixture, startingAt: 110)

        XCTAssertNotNil(fixture.defaults.string(forKey: "nativeStartupRecoveryRelease.v1"))
        XCTAssertNotNil(fixture.system.maintenanceTimer,
            "A known running owner with an incomplete AX inventory keeps discovery alive")
        XCTAssertFalse(fixture.model.managementItems.contains { $0.bundleIdentifier == "org.example.NoStatusItem" })
        let saved = try XCTUnwrap(fixture.model.items.first { $0.bundleIdentifier == "org.example.NoStatusItem" })
        XCTAssertFalse(saved.isAvailable)
        XCTAssertTrue(saved.isAwaitingDiscovery)
        XCTAssertFalse(saved.canMove)
    }

    @MainActor
    func testRecoveryHasPriorityAndRehidesKnownAppsWhileWaitingForOneLateIcon() async throws {
        let late = "org.example.LateNativeStatusItem"
        let fixture = try makeFixture(choices: [bundle: .collapsible, late: .alwaysHidden],
            nativeStartupRecovery: true)
        defer { fixture.dispose() }
        let (model, system) = (fixture.model, fixture.system)
        system.nativeAssessmentAuthoritative = true
        system.runningBundles = [bundle, late]
        system.managedBundles = [bundle]
        system.allowed[bundle] = false
        let host = MenuBarOwner(pid: 20001, bundleIdentifier: "com.apple.MenuBarAgent",
            name: "MenuBarAgent", launchTime: 100)
        // Ordinary launch discovery and the 30-second pending batch are both
        // overdue. Neither should delay the recovery scan or race its hold.
        model.noteApplicationLaunch(host)
        try fireMaintenance(system, at: 130)
        await model.waitForTestingOperations()
        XCTAssertEqual(system.restoredBundles, [bundle])
        XCTAssertEqual(model.desiredNativeAssessmentBundles, [bundle])
        XCTAssertTrue(system.visibilityBatches.isEmpty)
        XCTAssertNotNil(system.maintenanceTimer)

        model.noteApplicationLaunch(host)
        addItem(to: system, id: "session:late", bundle: late, pid: 10001)
        try fireMaintenance(system, at: 133)
        await model.waitForTestingOperations()
        XCTAssertEqual(model.desiredNativeAssessmentBundles, [bundle, late])
        XCTAssertEqual(system.restoredBundles, [bundle])
        XCTAssertEqual(Set(system.hiddenBundles), [bundle, late])
        XCTAssertEqual(model.trayPlacementOutstandingCount, 0)
    }

    @MainActor
    func testRefreshStartedByPermissionCheckPreservesPendingNativeScanAndItsRetryDeadline() async throws {
        let late = "org.example.LateNativeStatusItem"
        let fixture = try makeFixture(choices: [bundle: .collapsible, late: .alwaysHidden],
            nativeStartupRecovery: true)
        defer { fixture.dispose() }
        let (model, system) = (fixture.model, fixture.system)
        system.nativeAssessmentAuthoritative = true
        system.runningBundles = [bundle, late]
        system.identities["session:late"] = ObservedItemGroupHistory.Identity(id: "session:late",
            pid: 10001, bundleIdentifier: late, launchTime: 100)
        system.managedBundles = [bundle]
        system.allowed[bundle] = false
        try fireMaintenance(system, at: 110)
        await model.waitForTestingOperations()
        XCTAssertEqual(model.desiredNativeAssessmentBundles, [bundle])

        var refreshes = 0
        system.beforeScan = { [weak model] in
            if model?.isRefreshing == true { refreshes += 1 }
        }
        system.onNextPermissionCheck = {
            XCTAssertFalse(model.panelInteractionBusy)
            model.refreshMenuItems()
            XCTAssertTrue(model.isRefreshing)
        }
        try fireMaintenance(system, at: 112)
        XCTAssertNil(system.onNextPermissionCheck)
        await model.waitForTestingOperations()
        XCTAssertEqual(refreshes, 1)
        XCTAssertNil(fixture.defaults.string(forKey: "nativeStartupEnvironment.v1"))
        XCTAssertEqual(model.desiredNativeAssessmentBundles, [bundle])

        addItem(to: system, id: "session:late", bundle: late, pid: 10001)
        try fireMaintenance(system, at: 112.99)
        await model.waitForTestingOperations()
        XCTAssertEqual(refreshes, 1)
        try fireMaintenance(system, at: 113)
        await model.waitForTestingOperations()
        XCTAssertEqual(refreshes, 2)
        XCTAssertEqual(system.restoredBundles, [bundle])
        XCTAssertEqual(model.desiredNativeAssessmentBundles, [bundle, late])
        XCTAssertNotNil(fixture.defaults.string(forKey: "nativeStartupEnvironment.v1"))
        XCTAssertNil(system.maintenanceTimer)
    }

    @MainActor
    func testNativeStartupRecoveryRetriesAnIncompleteInventoryBeforeRehiding() async throws {
        let lateBundle = "org.example.LateNativeStatusItem"
        let fixture = try makeFixture(
            choices: [bundle: .collapsible, lateBundle: .collapsible],
            nativeStartupRecovery: true)
        defer { fixture.dispose() }
        fixture.system.runningBundles = [bundle, lateBundle]

        try fireMaintenance(fixture.system, at: 110)
        await fixture.model.waitForTestingOperations()
        XCTAssertNil(fixture.defaults.string(forKey: "nativeStartupRecoveryRelease.v1"))
        XCTAssertNotNil(fixture.system.maintenanceTimer)
        XCTAssertTrue(fixture.system.allowed[lateBundle] ?? true)

        addItem(to: fixture.system, id: "session:late-native", bundle: lateBundle, pid: 10001)
        try fireMaintenance(fixture.system, at: 113)
        await fixture.model.waitForTestingOperations()

        XCTAssertNotNil(fixture.defaults.string(forKey: "nativeStartupRecoveryRelease.v1"))
        XCTAssertNil(fixture.system.maintenanceTimer)
        XCTAssertEqual(Set(fixture.system.hiddenBundles), Set([bundle, lateBundle]))
        XCTAssertTrue(fixture.model.managementItems.contains { $0.bundleIdentifier == lateBundle })
    }

    @MainActor
    func testNativeStartupRecoveryKeepsUnobservedRunningApplicationVisibleAfterRetryBudget() async throws {
        let lateBundle = "org.example.PersistentlyLateNativeStatusItem"
        let fixture = try makeFixture(
            choices: [bundle: .collapsible, lateBundle: .collapsible],
            nativeStartupRecovery: true)
        defer { fixture.dispose() }
        fixture.system.runningBundles = [bundle, lateBundle]
        fixture.system.identities["late-owner"] = ObservedItemGroupHistory.Identity(
            id: "late-owner", pid: 10001, bundleIdentifier: lateBundle, launchTime: 100)

        try await exhaustNativeStartupRecovery(fixture, startingAt: 110)

        XCTAssertNotNil(fixture.defaults.string(forKey: "nativeStartupRecoveryRelease.v1"))
        XCTAssertNotNil(fixture.system.maintenanceTimer,
            "A running application missing from AX must retain a low-frequency discovery retry")
        XCTAssertEqual(fixture.system.hiddenBundles, [bundle])
        XCTAssertTrue(fixture.system.allowed[lateBundle] ?? true,
            "A running application missing from the final AX inventory must remain visible")

        fixture.system.uptime = 160
        try XCTUnwrap(fixture.system.maintenanceTimer).fire()
        await fixture.model.waitForTestingOperations()
        XCTAssertNotNil(fixture.system.maintenanceTimer)

        fixture.system.snapshots.append(MenuBarItemSnapshot(
            id: "session:late-native", processIdentifier: 10001, name: "Fixture",
            ownerName: "Fixture", bundleIdentifier: lateBundle,
            frame: CGRect(x: 0, y: 0, width: 22, height: 22),
            hasReliableGeometry: true, canMove: true, detail: "",
            persistentIdentity: false, ownIdentifier: nil))
        fixture.system.identities["session:late-native"] =
            fixture.system.identities.removeValue(forKey: "late-owner")!
        fixture.system.uptime = 220
        try XCTUnwrap(fixture.system.maintenanceTimer).fire()
        await fixture.model.waitForTestingOperations()
        XCTAssertNil(fixture.system.maintenanceTimer,
            "Observing the late status item must retire the persistent retry")
    }

    @MainActor
    func testThirdNativeStartupAttemptStillRunsItsPendingScan() {
        XCTAssertTrue(MenuTidyModel.nativeStartupRecoveryShouldScan(
            attempt: 3, scanPending: true, retryCount: 3))
        XCTAssertFalse(MenuTidyModel.nativeStartupRecoveryShouldScan(
            attempt: 3, scanPending: false, retryCount: 3))
        XCTAssertFalse(MenuTidyModel.nativeStartupRecoveryShouldScan(
            attempt: 4, scanPending: true, retryCount: 3))
    }

    @MainActor
    func testProcessStartKeepsSavedBundleAsDiscoveryHintEvenWithoutVersionChanges() throws {
        let current = ProcessInfo.processInfo.operatingSystemVersion
        let signature = "\(current.majorVersion).\(current.minorVersion).\(current.patchVersion)"
        let release = (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String).map { version in
            let build = (Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String) ?? ""
            return build.isEmpty ? version : "\(version) (\(build))"
        }
        let fixture = try makeFixture(nativeStartupRecovery: true,
            startupEnvironmentMarker: signature, startupReleaseMarker: release)
        defer { fixture.dispose() }

        XCTAssertEqual(fixture.model.hiddenApplicationDiscoveryBundles, [bundle])
        XCTAssertNotNil(fixture.system.maintenanceTimer)
    }

    @MainActor
    func testReleaseChangeKeepsSavedBundleAsDiscoveryHintWhenEnvironmentIsUnchanged() throws {
        guard let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
              !version.isEmpty else { return }
        let current = ProcessInfo.processInfo.operatingSystemVersion
        let environment = "\(current.majorVersion).\(current.minorVersion).\(current.patchVersion)"
        let fixture = try makeFixture(nativeStartupRecovery: true,
            startupEnvironmentMarker: environment,
            startupReleaseMarker: "previous-release")
        defer { fixture.dispose() }

        XCTAssertEqual(fixture.model.hiddenApplicationDiscoveryBundles, [bundle])
        XCTAssertNotNil(fixture.system.maintenanceTimer)
    }

    @MainActor
    private func finishStartupAttempt(_ fixture: Fixture, at uptime: TimeInterval) async throws {
        try fireMaintenance(fixture.system, at: uptime)
        await fixture.model.waitForTestingOperations()
        try fireMaintenance(fixture.system, at: uptime + 0.05)
        await fixture.model.waitForTestingOperations()
    }

    @MainActor
    private func exhaustNativeStartupRecovery(_ fixture: Fixture, startingAt uptime: TimeInterval) async throws {
        for offset in [0.0, 3.0, 9.0] {
            guard fixture.system.maintenanceTimer != nil else { break }
            try fireMaintenance(fixture.system, at: uptime + offset)
            await fixture.model.waitForTestingOperations()
        }
    }

    @MainActor
    private func fireMaintenance(_ system: MenuTidyTestEnvironment, at uptime: TimeInterval) throws {
        system.uptime = uptime
        let timer = try XCTUnwrap(system.maintenanceTimer)
        XCTAssertTrue(timer.isValid)
        timer.fire()
    }

    @MainActor
    private func addItem(to system: MenuTidyTestEnvironment, id: String, bundle: String, pid: Int32) {
        system.snapshots.append(MenuBarItemSnapshot(id: id, processIdentifier: pid,
            name: "Fixture", ownerName: "Fixture", bundleIdentifier: bundle,
            frame: CGRect(x: 0, y: 0, width: 22, height: 22), hasReliableGeometry: true,
            canMove: true, detail: "", persistentIdentity: false, ownIdentifier: nil))
        system.identities[id] = ObservedItemGroupHistory.Identity(id: id, pid: pid,
            bundleIdentifier: bundle, launchTime: 100)
    }

    @MainActor
    private func makeFixture(enabled: Bool? = nil, completedSetup: Bool = true,
                             choices: [String: ItemVisibility]? = nil,
                             nativeStartupRecovery: Bool = false,
                             startupEnvironmentMarker: String? = nil,
                             startupReleaseMarker: String? = nil) throws -> Fixture {
        let suite = "dev.hdh.MenuTidy.tests.startup.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set(false, forKey: "periodicApplyPending")
        defaults.set(completedSetup, forKey: "hasCompletedSetup")
        defaults.set(false, forKey: "shortcutEnabled")
        defaults.set(false, forKey: "autoCollapse")
        if let enabled { defaults.set(enabled, forKey: "startupApplyPending") }
        var savedChoices = NativeTrayChoices()
        for (bundle, group) in choices ?? [bundle: .collapsible] {
            _ = savedChoices.set(bundle: bundle, group: group)
        }
        defaults.set(try JSONEncoder().encode(savedChoices), forKey: "nativeTrayChoices.v1")
        if let startupEnvironmentMarker {
            defaults.set(startupEnvironmentMarker, forKey: "nativeStartupEnvironment.v1")
        }
        if let startupReleaseMarker {
            defaults.set(startupReleaseMarker, forKey: "nativeStartupRecoveryRelease.v1")
        }
        let system = MenuTidyTestEnvironment()
        system.nativeStartupRecoveryEnabled = nativeStartupRecovery
        system.uptime = 100
        addItem(to: system, id: "session:startup", bundle: bundle, pid: 10000)
        return Fixture(model: MenuTidyModel(testing: system, defaults: defaults), system: system,
            defaults: defaults, suite: suite)
    }

    @MainActor
    private struct Fixture {
        let model: MenuTidyModel
        let system: MenuTidyTestEnvironment
        let defaults: UserDefaults
        let suite: String

        func dispose() {
            model.stop()
            defaults.removePersistentDomain(forName: suite)
        }
    }
}
