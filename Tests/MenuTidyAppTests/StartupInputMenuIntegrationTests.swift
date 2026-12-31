import Foundation
import MenuTidyCore
import XCTest
@testable import MenuTidy

final class StartupInputMenuIntegrationTests: XCTestCase {
    private let inputID = MenuItemIdentity.systemInputMenuID
    private let inputBundle = "com.apple.TextInputMenuAgent"
    private let appBundle = "org.example.StartupInputCompanion"

    @MainActor
    func testEarlyHideSurvivesRefreshAndApplicationRebindButQuitRestoresTheMenu() async throws {
        let fixture = try makeFixture()
        defer { fixture.dispose() }
        let (model, system, menu) = (fixture.model, fixture.system, fixture.menu)

        await fixture.refresh()
        XCTAssertEqual(menu.hides, 1)
        XCTAssertTrue(menu.managed)
        XCTAssertFalse(menu.allowed)
        XCTAssertTrue(system.visibilityBatches.isEmpty)
        XCTAssertTrue(system.hiddenBundles.isEmpty)
        XCTAssertTrue(model.requiresTerminationCleanup, "Quitting before application rebind must still restore this menu")
        XCTAssertFalse(try XCTUnwrap(model.items.first { $0.id == inputID }).isPending)

        await fixture.refresh()
        XCTAssertEqual(menu.hides, 1)
        XCTAssertTrue(system.visibilityBatches.isEmpty)
        try await fixture.runStartupRecovery()
        XCTAssertEqual(system.hiddenBundles, [appBundle])
        XCTAssertEqual(menu.restores, 0, "Application discovery must not expose the confirmed input menu")
        XCTAssertEqual(menu.hides, 1)
        XCTAssertFalse(menu.allowed)
        XCTAssertTrue(menu.managed)
        let row = try XCTUnwrap(model.items.first { $0.id == inputID })
        XCTAssertTrue(row.isAvailable)
        XCTAssertFalse(row.isPending)
        XCTAssertEqual(row.group, .collapsible)
        XCTAssertEqual(model.trayPlacementOutstandingCount, 0)

        let canTerminate = await model.prepareForTermination()
        XCTAssertTrue(canTerminate)
        XCTAssertEqual(menu.restores, 1)
        XCTAssertTrue(menu.allowed)
        XCTAssertFalse(menu.managed)
        XCTAssertTrue(system.managedBundles.isEmpty)
    }

    @MainActor
    func testCompletedStartupPreservesInputAndCompanionAcrossLayoutAndUnlockUntilQuit() async throws {
        let fixture = try makeFixture()
        defer { fixture.dispose() }
        let (model, system, menu) = (fixture.model, fixture.system, fixture.menu)
        model.noteRunningApplications(system.identities.values.map {
            MenuBarOwner(pid: $0.pid, bundleIdentifier: $0.bundleIdentifier, name: "Fixture", launchTime: $0.launchTime)
        })
        await fixture.refresh()
        try await fixture.runStartupRecovery()
        XCTAssertEqual(menu.hides, 1)
        XCTAssertEqual(menu.restores, 0)
        let previousRestores = system.restoredBundles
        system.beforeScan = {
            XCTAssertFalse(menu.allowed)
            XCTAssertTrue(menu.managed)
            XCTAssertEqual(system.allowed[self.appBundle], false)
        }
        defer { system.beforeScan = nil }
        system.uptime = 120
        model.screenLayoutDidChange()
        for time in [122.0, 126, 130, 138, 154] {
            system.uptime = time
            try XCTUnwrap(system.maintenanceTimer).fire()
            await model.waitForTestingOperations()
        }
        XCTAssertEqual(system.displayAssessmentReleases, 0)
        XCTAssertEqual(system.displayAssessmentRefreshes, 5)
        XCTAssertNil(system.maintenanceTimer)
        model.setDesktopSessionAvailableForTesting(false)
        model.setDesktopSessionAvailableForTesting(true)
        system.uptime = 157
        try XCTUnwrap(system.maintenanceTimer).fire()
        await model.waitForTestingOperations()
        XCTAssertNil(system.maintenanceTimer)
        XCTAssertEqual(menu.hides, 1)
        XCTAssertEqual(menu.restores, 0)
        XCTAssertEqual(system.restoredBundles, previousRestores)
        XCTAssertFalse(try XCTUnwrap(model.items.first { $0.id == inputID }).isPending)
        system.beforeScan = nil
        let accepted = await model.prepareForTermination()
        XCTAssertTrue(accepted)
        XCTAssertEqual(menu.restores, 1)
        XCTAssertTrue(menu.allowed)
    }

    @MainActor
    func testDisplayChangeDuringInputHideRequiresTwoNewReadsWithoutTogglingAgain() async throws {
        let f = try makeFixture()
        defer { f.system.beforeVisibilityReadForItem = nil; f.dispose() }
        var reads = 0
        f.system.beforeVisibilityReadForItem = { id in
            guard id == MenuItemIdentity.systemInputMenuID else { return }
            reads += 1
            if reads == 1 { f.model.screenLayoutDidChange() }
        }
        await f.refresh()
        XCTAssertEqual(reads, 3)
        XCTAssertEqual(f.menu.hides, 1)
        XCTAssertEqual(f.menu.restores, 0)
        XCTAssertFalse(f.menu.allowed)
    }

    @MainActor
    func testInputOwnerReplacementDuringHideRollsBackOurOwnWrite() async throws {
        let f = try makeFixture()
        defer { f.system.beforeVisibilityReadForItem = nil; f.dispose() }
        f.system.beforeVisibilityReadForItem = { id in
            guard id == MenuItemIdentity.systemInputMenuID, let old = f.system.identities[id] else { return }
            f.system.identities[id] = .init(id: id, pid: old.pid, bundleIdentifier: old.bundleIdentifier,
                launchTime: old.launchTime + 1)
        }
        await f.refresh()
        XCTAssertEqual(f.menu.hides, 1)
        XCTAssertEqual(f.menu.restores, 1)
        XCTAssertTrue(f.menu.allowed)
        XCTAssertFalse(f.menu.managed)
    }

    @MainActor
    func testStartupWithRevokedAccessRestoresInheritedInputReceiptWithoutScanning() throws {
        let suite = "dev.hdh.MenuTidy.tests.startup-revoked.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "hasCompletedSetup")
        defaults.set(try JSONEncoder().encode(NativeTrayChoices(existing: [appBundle: .collapsible])),
                     forKey: "nativeTrayChoices.v1")
        let system = MenuTidyTestEnvironment()
        system.nativeStartupRecoveryEnabled = true
        system.nativeAssessmentAuthoritative = true
        system.accessibilityGranted = false
        let menu = MenuTidyTestEnvironment.InputMenu()
        menu.managed = true
        menu.allowed = false
        system.inputMenu = menu
        system.beforeScan = { XCTFail("Restoring a receipt does not require AX") }
        let model = MenuTidyModel(testing: system, defaults: defaults)
        defer { model.stop() }
        XCTAssertEqual(menu.restores, 1)
        XCTAssertEqual(menu.hides, 0)
        XCTAssertTrue(menu.allowed)
        XCTAssertFalse(menu.managed)
        XCTAssertFalse(model.isRefreshing)
        XCTAssertFalse(model.accessibilityGranted)
    }

    @MainActor
    func testAHiddenPreferenceWithoutThisProcessConfirmationCannotBeAdopted() async throws {
        for inheritedReceipt in [false, true] {
            let fixture = try makeFixture()
            defer { fixture.dispose() }
            fixture.menu.allowed = false
            fixture.menu.managed = inheritedReceipt
            await fixture.refresh()
            XCTAssertEqual(fixture.menu.hides, 0)
            XCTAssertEqual(fixture.menu.restores, 0)
            XCTAssertEqual(fixture.menu.managed, inheritedReceipt)
            XCTAssertFalse(fixture.menu.allowed)
            if inheritedReceipt {
                try await fixture.runStartupRecovery()
                XCTAssertEqual(fixture.menu.restores, 1)
            }
        }
    }

    @MainActor
    func testFailedRefreshOrUnverifiedSourceCannotUseAPreloadedInputRow() async throws {
        for failScan in [true, false] {
            let fixture = try makeFixture()
            defer { fixture.dispose() }
            if failScan {
                fixture.system.beforeScan = { throw MenuBarAccessError.rejected }
            } else {
                fixture.menu.sourceVerified = false
            }
            await fixture.refresh()
            XCTAssertEqual(fixture.menu.hides, 0)
            XCTAssertTrue(fixture.menu.allowed)
            XCTAssertFalse(fixture.menu.managed)
            XCTAssertTrue(fixture.system.visibilityBatches.isEmpty)
        }
    }

    @MainActor
    func testEarlyDiscoveryLeavesVisibleRulesAndUnconfirmedDraftsUntouched() async throws {
        let visible = try makeFixture(saved: .visible)
        defer { visible.dispose() }
        await visible.refresh()
        XCTAssertEqual(visible.menu.hides, 0)
        XCTAssertFalse(visible.menu.managed)

        for choice in [ItemVisibility.visible, .alwaysHidden] {
            let fixture = try makeFixture(draft: choice)
            defer { fixture.dispose() }
            await fixture.refresh()
            XCTAssertEqual(fixture.menu.hides, 0)
            XCTAssertEqual(fixture.model.trayPlacementGroup(id: inputID), choice)
            let saved = try XCTUnwrap(fixture.defaults.data(forKey: "itemDrafts.v1"))
            XCTAssertEqual(try JSONDecoder().decode(PendingDraftStore.self, from: saved).records.map(\.rule.visibility),
                           [choice])
        }
    }

    @MainActor
    func testSamePIDWithANewLaunchTimeOrChangedReceiptRequiresOrdinaryRecovery() async throws {
        for replaceOwner in [true, false] {
            let fixture = try makeFixture()
            defer { fixture.dispose() }
            await fixture.refresh()
            XCTAssertEqual(fixture.menu.hides, 1)
            if replaceOwner {
                let original = try XCTUnwrap(fixture.system.identities[inputID])
                fixture.system.identities[inputID] = ObservedItemGroupHistory.Identity(id: inputID,
                    pid: original.pid, bundleIdentifier: inputBundle, launchTime: original.launchTime + 1)
            } else {
                fixture.menu.receiptMatches = false
            }
            try await fixture.runStartupRecovery()
            // A new scan may legitimately hide the item again. Count the
            // restore itself so a final hidden state cannot mask stale reuse.
            XCTAssertEqual(fixture.menu.restores, 1, "Owner replaced: \(replaceOwner)")
        }
    }

    @MainActor
    private func makeFixture(saved: ItemVisibility = .collapsible, draft: ItemVisibility? = nil) throws -> Fixture {
        let suite = "dev.hdh.MenuTidy.tests.startup-input.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set(true, forKey: "hasCompletedSetup")
        defaults.set(true, forKey: "startupApplyPending")
        defaults.set(false, forKey: "periodicApplyPending")
        defaults.set(false, forKey: "shortcutEnabled")
        var rule = ItemRule(id: inputID, name: "Input", bundleIdentifier: inputBundle, visibility: saved)
        defaults.set(try JSONEncoder().encode(ItemRuleBook(rules: [inputID: rule])), forKey: "itemRules.v1")
        defaults.set(try JSONEncoder().encode(NativeTrayChoices(existing: [appBundle: .collapsible])),
                     forKey: "nativeTrayChoices.v1")
        if let draft {
            rule.visibility = draft
            let store = try PendingDraftStore(unassociatedRules: [rule])
            defaults.set(try JSONEncoder().encode(store), forKey: "itemDrafts.v1")
        }

        let system = MenuTidyTestEnvironment()
        let menu = MenuTidyTestEnvironment.InputMenu()
        system.inputMenu = menu
        system.nativeStartupRecoveryEnabled = true
        system.nativeAssessmentAuthoritative = true
        system.runningBundles = [appBundle, inputBundle]
        system.uptime = 100
        for (id, bundle, pid) in [(inputID, inputBundle, Int32(10001)), ("session:companion", appBundle, Int32(10002))] {
            system.snapshots.append(MenuBarItemSnapshot(id: id, processIdentifier: pid,
                name: id == inputID ? "Input" : "Companion", ownerName: "Fixture", bundleIdentifier: bundle,
                frame: CGRect(x: id == inputID ? 0 : 30, y: 0, width: 22, height: 22), hasReliableGeometry: true,
                canMove: true, detail: "", persistentIdentity: id == inputID, ownIdentifier: nil))
            system.identities[id] = ObservedItemGroupHistory.Identity(id: id, pid: pid,
                bundleIdentifier: bundle, launchTime: 90)
        }
        return Fixture(model: MenuTidyModel(testing: system, defaults: defaults), system: system,
                       menu: menu, defaults: defaults, suite: suite)
    }

    @MainActor
    private struct Fixture {
        let model: MenuTidyModel
        let system: MenuTidyTestEnvironment
        let menu: MenuTidyTestEnvironment.InputMenu
        let defaults: UserDefaults
        let suite: String

        func refresh() async {
            model.refreshMenuItems()
            await model.waitForTestingOperations()
        }

        func runStartupRecovery() async throws {
            system.uptime = 110
            try XCTUnwrap(system.maintenanceTimer).fire()
            await model.waitForTestingOperations()
        }

        func dispose() {
            model.stop()
            defaults.removePersistentDomain(forName: suite)
        }
    }
}
