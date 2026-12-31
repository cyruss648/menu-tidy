import Foundation
import MenuTidyCore
import XCTest
@testable import MenuTidy

final class NativeTrayIntegrationTests: XCTestCase {
    private let bundle = "org.example.MenuTidyFixture"

    @MainActor
    private func environment(_ rules: [ItemRule]) -> MenuTidyTestEnvironment {
        let result = MenuTidyTestEnvironment()
        for (index, rule) in rules.enumerated() {
            let pid = Int32(10000 + index)
            result.snapshots.append(MenuBarItemSnapshot(id: rule.id, processIdentifier: pid,
                name: rule.name, ownerName: rule.name, bundleIdentifier: rule.bundleIdentifier,
                frame: CGRect(x: index * 30, y: 0, width: 22, height: 22), hasReliableGeometry: true,
                canMove: true, detail: "", persistentIdentity: rule.id.hasPrefix("item:"), ownIdentifier: nil))
            result.identities[rule.id] = ObservedItemGroupHistory.Identity(id: rule.id, pid: pid,
                bundleIdentifier: rule.bundleIdentifier, launchTime: 100)
        }
        return result
    }

    private func rule(_ id: String, _ group: ItemVisibility, name: String = "Fixture") -> ItemRule {
        ItemRule(id: id, name: name, bundleIdentifier: bundle, visibility: group)
    }

    private func save(_ rules: [ItemRule], to defaults: UserDefaults) throws {
        defaults.set(try JSONEncoder().encode(ItemRuleBook(rules: Dictionary(uniqueKeysWithValues:
            rules.map { ($0.id, $0) }))), forKey: "itemRules.v1")
        defaults.set(true, forKey: "hasCompletedSetup")
    }

    private func choices(_ defaults: UserDefaults) throws -> NativeTrayChoices {
        try JSONDecoder().decode(NativeTrayChoices.self,
            from: XCTUnwrap(defaults.data(forKey: "nativeTrayChoices.v1")))
    }

    @MainActor
    func testCanonicalNativeConfirmationConsumesFormerNotchAndOldSessionDrafts() async throws {
        let suite = "dev.hdh.MenuTidy.tests.native-old-sources.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "hasCompletedSetup")
        defaults.set(false, forKey: "startupApplyPending")
        defaults.set(false, forKey: "periodicApplyPending")
        defaults.set(try JSONEncoder().encode(NativeTrayChoices(existing: [bundle: .collapsible])), forKey: "nativeTrayChoices.v1")
        let old = [rule("item:AtollNotch", .collapsible, name: "Timer window"),
            rule("session:previous-run", .collapsible, name: "Status item")]
        defaults.set(try JSONEncoder().encode(PendingDraftStore(unassociatedRules: old)), forKey: "itemDrafts.v1")
        let system = environment([rule("session:canonical-status", .visible)])
        let model = MenuTidyModel(testing: system, defaults: defaults)
        defer { model.stop() }
        XCTAssertEqual(model.trayPlacementOutstandingCount, 1)
        model.refreshMenuItems()
        await model.waitForTestingOperations()
        XCTAssertEqual(system.hiddenBundles, [bundle])
        XCTAssertEqual(model.managementItems.count, 1)
        XCTAssertEqual(model.panelItems.count, 1)
        XCTAssertEqual(model.trayPlacementOutstandingCount, 0)
        XCTAssertEqual(model.trayRetryCount, 0)
        XCTAssertTrue(model.offlineDrafts.isEmpty)
        let persisted = try JSONDecoder().decode(PendingDraftStore.self,
            from: XCTUnwrap(defaults.data(forKey: "itemDrafts.v1")))
        XCTAssertTrue(persisted.records.isEmpty)
        model.stop()
        let relaunched = MenuTidyModel(testing: environment([rule("session:new-canonical-status", .visible)]), defaults: defaults)
        defer { relaunched.stop() }
        relaunched.refreshMenuItems()
        await relaunched.waitForTestingOperations()
        XCTAssertEqual(relaunched.trayPlacementOutstandingCount, 0)
        XCTAssertTrue(relaunched.offlineDrafts.isEmpty)
    }

    @MainActor
    func testObservedSingleComponentApplicationBundleIsSavedWithNativeEvidence() async throws {
        let suite = "dev.hdh.MenuTidy.tests.single-component-bundle.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "hasCompletedSetup")
        defaults.set(false, forKey: "startupApplyPending")
        defaults.set(false, forKey: "periodicApplyPending")
        let rule = ItemRule(id: "session:st", name: "st", bundleIdentifier: "st", visibility: .visible)
        let system = environment([rule])
        system.snapshots[0].presentationIdentity = .application(bundle: "st")
        let model = MenuTidyModel(testing: system, defaults: defaults)
        defer { model.stop() }

        model.requestTrayPlacement(id: rule.id, group: .collapsible)
        await model.waitForTestingOperations()

        let saved = try choices(defaults)
        XCTAssertEqual(saved.group(bundle: "st"), .collapsible)
        XCTAssertTrue(saved.accepts(bundle: "st", excluding: []))
        XCTAssertFalse(NativeTrayChoices.accepts(bundle: "st", excluding: []))
    }

    @MainActor
    func testFailedCanonicalNativeConfirmationPreservesBothOriginalDraftReceipts() async throws {
        let suite = "dev.hdh.MenuTidy.tests.native-failure-receipts.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "hasCompletedSetup")
        defaults.set(false, forKey: "startupApplyPending")
        defaults.set(false, forKey: "periodicApplyPending")
        defaults.set(try JSONEncoder().encode(NativeTrayChoices(existing: [bundle: .collapsible])), forKey: "nativeTrayChoices.v1")
        let original = try PendingDraftStore(unassociatedRules: [rule("item:AtollNotch", .collapsible), rule("session:old", .collapsible)])
        defaults.set(try JSONEncoder().encode(original), forKey: "itemDrafts.v1")
        let system = environment([rule("session:canonical-status", .visible)])
        system.beforeVisibilityRead = { throw MenuBarAccessError.rejected }
        let model = MenuTidyModel(testing: system, defaults: defaults)
        defer { model.stop() }
        model.refreshMenuItems()
        await model.waitForTestingOperations()
        XCTAssertEqual(model.trayPlacementOutstandingCount, 1)
        XCTAssertEqual(model.trayRetryCount, 1)
        let persisted = try JSONDecoder().decode(PendingDraftStore.self,
            from: XCTUnwrap(defaults.data(forKey: "itemDrafts.v1")))
        XCTAssertEqual(persisted.records, original.records)
        XCTAssertEqual(try choices(defaults).group(bundle: bundle), .collapsible)
        XCTAssertEqual(system.allowed[bundle], true, "A failed write restores visibility before retaining the failure")
    }

    @MainActor
    func testNativeApplicationConfirmationPreservesOtherCategoriesAndOtherApplications() async throws {
        let suite = "dev.hdh.MenuTidy.tests.native-mixed-drafts.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "hasCompletedSetup")
        defaults.set(false, forKey: "startupApplyPending")
        defaults.set(false, forKey: "periodicApplyPending")
        defaults.set(try JSONEncoder().encode(NativeTrayChoices(existing: [bundle: .collapsible])), forKey: "nativeTrayChoices.v1")
        let matching = rule("item:former-window", .collapsible)
        let different = rule("session:old-different-choice", .alwaysHidden)
        let other = ItemRule(id: "session:other-app", name: "Fixture", bundleIdentifier: bundle + ".helper", visibility: .collapsible)
        let original = try PendingDraftStore(unassociatedRules: [matching, different, other])
        defaults.set(try JSONEncoder().encode(original), forKey: "itemDrafts.v1")
        let model = MenuTidyModel(testing: environment([rule("session:canonical-status", .visible)]), defaults: defaults)
        defer { model.stop() }
        model.refreshMenuItems()
        await model.waitForTestingOperations()
        let persisted = try JSONDecoder().decode(PendingDraftStore.self,
            from: XCTUnwrap(defaults.data(forKey: "itemDrafts.v1")))
        XCTAssertEqual(persisted.records, original.records.filter { $0.rule != matching })
        XCTAssertEqual(model.trayPlacementOutstandingCount, 0)
    }

    @MainActor
    func testAutomaticReconnectPreservesEveryConflictingLegacyCategoryInEitherOrder() async throws {
        for groups: [ItemVisibility] in [[.visible, .alwaysHidden], [.alwaysHidden, .visible],
                                         [.collapsible, .alwaysHidden], [.alwaysHidden, .collapsible]] {
            let suite = "dev.hdh.MenuTidy.tests.\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            let original = [rule("item:a", groups[0], name: "A"), rule("item:b", groups[1], name: "B")]
            try save(original, to: defaults)
            let system = environment(original)
            let model = MenuTidyModel(testing: system, defaults: defaults)
            defer { model.stop() }
            model.refreshMenuItems()
            await model.waitForTestingOperations()
            XCTAssertNil(try choices(defaults).group(bundle: bundle))
            XCTAssertTrue(system.hiddenBundles.isEmpty)
            XCTAssertTrue(system.restoredBundles.isEmpty)
            for originalRule in original {
                XCTAssertEqual(model.trayPlacementGroup(id: originalRule.id), originalRule.visibility)
                XCTAssertTrue(model.trayPlacementFailure(id: originalRule.id)?.sourceText.contains("不同的旧分类") == true)
            }
            let reloaded = try JSONDecoder().decode(ItemRuleBook.self, from: XCTUnwrap(defaults.data(forKey: "itemRules.v1")))
            XCTAssertEqual(reloaded.rules, Dictionary(uniqueKeysWithValues: original.map { ($0.id, $0) }))
        }
    }

    @MainActor
    func testExplicitChoiceResolvesLegacyConflictAndConfirmsEverySibling() async throws {
        let suite = "dev.hdh.MenuTidy.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let original = [rule("item:a", .visible, name: "A"), rule("item:b", .alwaysHidden, name: "B")]
        try save(original, to: defaults)
        let system = environment(original)
        let model = MenuTidyModel(testing: system, defaults: defaults)
        defer { model.stop() }
        model.refreshMenuItems()
        await model.waitForTestingOperations()
        model.requestTrayPlacement(id: "item:b", group: .collapsible)
        await model.waitForTestingOperations()
        XCTAssertEqual(system.hiddenBundles, [bundle])
        XCTAssertEqual(try choices(defaults).group(bundle: bundle), .collapsible)
        XCTAssertTrue(model.items.allSatisfy { $0.group == .collapsible && !$0.isPending })
        XCTAssertTrue(model.itemApplicationIssues.isEmpty)
    }

    @MainActor
    func testNewerStableDraftIsNotMaskedByStartupMigrationAndAppliesThroughReconnect() async throws {
        let suite = "dev.hdh.MenuTidy.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let original = rule("item:stable", .visible)
        try save([original], to: defaults)
        var drafts = PendingDraftStore()
        try drafts.set(rule(original.id, .alwaysHidden), sessionIdentity: nil)
        defaults.set(try JSONEncoder().encode(drafts), forKey: "itemDrafts.v1")
        let system = environment([original])
        let model = MenuTidyModel(testing: system, defaults: defaults)
        defer { model.stop() }
        XCTAssertNil(try choices(defaults).group(bundle: bundle))
        XCTAssertEqual(model.trayPlacementGroup(id: original.id), .alwaysHidden)
        model.refreshMenuItems()
        await model.waitForTestingOperations()
        XCTAssertEqual(system.hiddenBundles, [bundle])
        XCTAssertEqual(try choices(defaults).group(bundle: bundle), .alwaysHidden)
        XCTAssertFalse(try XCTUnwrap(model.items.first).isPending)
    }

    @MainActor
    func testUnassociatedConflictingDraftCannotBeMigratedOrConsumedByReconnect() async throws {
        let suite = "dev.hdh.MenuTidy.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let original = rule("item:stable", .visible)
        try save([original], to: defaults)
        let draft = rule("session:old", .alwaysHidden)
        let drafts = try PendingDraftStore(unassociatedRules: [draft])
        defaults.set(try JSONEncoder().encode(drafts), forKey: "itemDrafts.v1")
        let model = MenuTidyModel(testing: environment([original]), defaults: defaults)
        defer { model.stop() }
        model.refreshMenuItems()
        await model.waitForTestingOperations()
        XCTAssertNil(try choices(defaults).group(bundle: bundle))
        XCTAssertEqual(model.offlineDrafts.map(\.rule), [draft])
        XCTAssertEqual(model.trayPlacementGroup(id: original.id), .visible)
        XCTAssertNotNil(model.trayPlacementFailure(id: original.id))
    }

    @MainActor
    func testSessionChoiceSurvivesOfflineRelaunchCanBeForgottenAndDoesNotResurrect() async throws {
        let suite = "dev.hdh.MenuTidy.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let original = rule("session:live", .visible)
        let system = environment([original])
        let model = MenuTidyModel(testing: system, defaults: defaults)
        model.requestTrayPlacement(id: original.id, group: .alwaysHidden)
        await model.waitForTestingOperations()
        XCTAssertEqual(system.hiddenBundles, [bundle])
        XCTAssertEqual(try choices(defaults).group(bundle: bundle), .alwaysHidden)
        let saved = try JSONDecoder().decode(ItemRuleBook.self, from: XCTUnwrap(defaults.data(forKey: "itemRules.v1")))
        let drafts = try JSONDecoder().decode(PendingDraftStore.self, from: XCTUnwrap(defaults.data(forKey: "itemDrafts.v1")))
        XCTAssertTrue(saved.rules.isEmpty)
        XCTAssertTrue(drafts.records.isEmpty)
        model.stop()

        let offline = MenuTidyModel(testing: MenuTidyTestEnvironment(), defaults: defaults)
        let row = try XCTUnwrap(offline.items.first { $0.bundleIdentifier == bundle })
        XCTAssertFalse(row.isAvailable)
        XCTAssertEqual(row.group, .alwaysHidden)
        XCTAssertTrue(offline.forgetItemAffectsApplication(id: row.id))
        XCTAssertTrue(offline.canForgetItem(id: row.id))
        offline.forgetItem(id: row.id)
        XCTAssertTrue(offline.items.isEmpty)
        XCTAssertNil(try choices(defaults).group(bundle: bundle))
        offline.stop()

        let relaunched = MenuTidyModel(testing: environment([original]), defaults: defaults)
        defer { relaunched.stop() }
        relaunched.refreshMenuItems()
        await relaunched.waitForTestingOperations()
        XCTAssertNil(try choices(defaults).group(bundle: bundle))
        XCTAssertEqual(relaunched.trayPlacementGroup(id: original.id), .visible)
        XCTAssertFalse(try XCTUnwrap(relaunched.items.first).isPending)
    }

    @MainActor
    func testOfflineApplicationChoiceIsNotDuplicatedAndCannotBeForgottenWhileSiblingIsLive() async throws {
        let suite = "dev.hdh.MenuTidy.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        try save([rule("item:missing", .alwaysHidden)], to: defaults)
        let live = rule("session:live", .visible)
        let model = MenuTidyModel(testing: environment([live]), defaults: defaults)
        defer { model.stop() }
        XCTAssertEqual(model.items.map(\.id), [live.id])
        XCTAssertFalse(model.canForgetItem(id: live.id))
    }

    @MainActor
    func testMatchingDraftForOneSiblingCannotRemoveAnotherSiblingFromStartupConflict() async throws {
        let suite = "dev.hdh.MenuTidy.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let original = [rule("item:a", .visible, name: "A"), rule("item:b", .alwaysHidden, name: "B")]
        try save(original, to: defaults)
        var drafts = PendingDraftStore()
        try drafts.set(original[0], sessionIdentity: nil)
        defaults.set(try JSONEncoder().encode(drafts), forKey: "itemDrafts.v1")
        let system = environment(original)
        let model = MenuTidyModel(testing: system, defaults: defaults)
        defer { model.stop() }
        XCTAssertNil(try choices(defaults).group(bundle: bundle))
        model.refreshMenuItems()
        await model.waitForTestingOperations()
        XCTAssertNil(try choices(defaults).group(bundle: bundle))
        XCTAssertTrue(system.hiddenBundles.isEmpty)
        XCTAssertEqual(model.trayPlacementGroup(id: "item:b"), .alwaysHidden)
        XCTAssertNotNil(model.trayPlacementFailure(id: "item:a"))
        XCTAssertNotNil(model.trayPlacementFailure(id: "item:b"))
    }

    @MainActor
    func testNewerExplicitChoiceSurvivesOlderConfirmationInFlight() async throws {
        let suite = "dev.hdh.MenuTidy.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let original = rule("session:live", .visible)
        let system = environment([original])
        let model = MenuTidyModel(testing: system, defaults: defaults)
        defer { model.stop() }
        system.beforeVisibilityRead = { [weak model, weak system] in
            system?.beforeVisibilityRead = nil
            model?.requestTrayPlacement(id: original.id, group: .visible)
        }
        model.requestTrayPlacement(id: original.id, group: .alwaysHidden)
        await model.waitForTestingOperations()
        XCTAssertEqual(try choices(defaults).group(bundle: bundle), .visible)
        XCTAssertEqual(model.trayPlacementGroup(id: original.id), .visible)
        XCTAssertFalse(try XCTUnwrap(model.items.first).isPending)
        XCTAssertEqual(system.allowed[bundle], true)
        XCTAssertEqual(system.hiddenBundles, [bundle])
        XCTAssertEqual(system.restoredBundles, [bundle])
    }

    @MainActor
    func testRefusedRelaunchReconfirmsVisibleAndHiddenChoicesWithoutRetryingRejectedItem() async throws {
        let suite = "dev.hdh.MenuTidy.tests.refused-relaunch-visibility.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "hasCompletedSetup")
        defaults.set(false, forKey: "startupApplyPending")
        defaults.set(false, forKey: "periodicApplyPending")
        let visibleBundle = "org.example.ConfirmedVisible"
        let rejectedBundle = "org.example.RejectedHide"
        let visible = ItemRule(id: "session:visible", name: "Visible", bundleIdentifier: visibleBundle, visibility: .visible)
        let hidden = rule("session:hidden", .collapsible, name: "Hidden")
        let rejected = ItemRule(id: "session:rejected", name: "Rejected", bundleIdentifier: rejectedBundle, visibility: .alwaysHidden)
        let saved = NativeTrayChoices(existing: [visibleBundle: .visible, bundle: .collapsible, rejectedBundle: .alwaysHidden])
        defaults.set(try JSONEncoder().encode(saved), forKey: "nativeTrayChoices.v1")
        let system = environment([visible, hidden, rejected])
        system.beforeVisibilityReadForItem = { id in
            if id == rejected.id { throw MenuBarAccessError.rejected }
        }
        let model = MenuTidyModel(testing: system, defaults: defaults)
        defer { model.stop() }

        // Discovery records all three attempts. The unmanaged visible item
        // receives positive evidence without a native target or a write.
        model.refreshMenuItems()
        await model.waitForTestingOperations()
        let initialWrites = [bundle: true, rejectedBundle: true]
        XCTAssertEqual(system.visibilityBatches, [initialWrites])
        XCTAssertEqual(system.managedBundles, [bundle])
        XCTAssertEqual(system.restoredBundles, [rejectedBundle])
        XCTAssertEqual(model.managementItems.filter(\.isPending).map(\.id), [rejected.id])
        XCTAssertNotNil(model.trayPlacementFailure(id: rejected.id))

        // After this point an accidental retry would succeed and hide the failure.
        system.beforeVisibilityReadForItem = nil
        var commits = 0
        let canTerminate = await model.prepareForTermination(commitRelaunch: {
            commits += 1
            XCTAssertTrue(system.managedBundles.isEmpty)
            XCTAssertEqual(system.restoredBundles, [rejectedBundle, self.bundle])
            XCTAssertEqual(system.allowed[self.bundle], true)
            return false
        })
        XCTAssertEqual(commits, 1)
        XCTAssertFalse(canTerminate)
        await model.waitForTestingOperations()
        XCTAssertFalse(try XCTUnwrap(model.managementItems.first { $0.id == visible.id }).isPending,
                       "An unmanaged visible choice must not lose its confirmation when the helper fails")
        XCTAssertFalse(try XCTUnwrap(model.managementItems.first { $0.id == hidden.id }).isPending)
        XCTAssertEqual(system.managedBundles, [bundle])
        XCTAssertEqual(system.allowed[bundle], false)
        XCTAssertEqual(system.visibilityBatches, [initialWrites, [bundle: true]])

        model.refreshMenuItems()
        await model.waitForTestingOperations()
        XCTAssertEqual(system.visibilityBatches, [initialWrites, [bundle: true]])
        XCTAssertEqual(model.managementItems.filter(\.isPending).map(\.id), [rejected.id])
        XCTAssertNotNil(model.trayPlacementFailure(id: rejected.id))
        XCTAssertEqual(try choices(defaults), saved)

        model.retryTrayPlacement(id: rejected.id)
        await model.waitForTestingOperations()
        XCTAssertEqual(system.visibilityBatches, [initialWrites, [bundle: true], [rejectedBundle: true]])
        XCTAssertNil(model.trayPlacementFailure(id: rejected.id))
        XCTAssertEqual(model.trayPlacementOutstandingCount, 0)
    }

    @MainActor
    func testRefusedRelaunchDoesNotReplayFailedEditForPreviouslyConfirmedSource() async throws {
        let suite = "dev.hdh.MenuTidy.tests.refused-relaunch-edit.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "hasCompletedSetup")
        defaults.set(false, forKey: "startupApplyPending")
        defaults.set(false, forKey: "periodicApplyPending")
        func savedDrafts() throws -> [PendingDraftRecord] {
            let data = try XCTUnwrap(defaults.data(forKey: "itemDrafts.v1"))
            return try JSONDecoder().decode(PendingDraftStore.self, from: data).records
        }

        let source = rule("session:edited", .collapsible)
        let system = environment([source])
        let model = MenuTidyModel(testing: system, defaults: defaults)
        defer { model.stop() }
        model.requestTrayPlacement(id: source.id, group: .collapsible)
        await model.waitForTestingOperations()
        XCTAssertEqual(system.managedBundles, [bundle])
        XCTAssertEqual(model.trayPlacementOutstandingCount, 0)
        XCTAssertEqual(try choices(defaults).group(bundle: bundle), .collapsible)
        XCTAssertTrue(try savedDrafts().isEmpty)

        // Both scans fail before publishing. The owner and source ID still
        // match the old confirmation, but the latest edit has never succeeded.
        var failedScans = 0
        system.beforeScan = {
            failedScans += 1
            throw MenuBarAccessError.rejected
        }
        model.requestTrayPlacement(id: source.id, group: .alwaysHidden)
        await model.waitForTestingOperations()
        system.beforeScan = nil
        XCTAssertEqual(failedScans, 2)
        XCTAssertEqual(system.visibilityBatches, [[bundle: true]])
        XCTAssertNotNil(model.trayPlacementFailure(id: source.id))
        let failedDrafts = try savedDrafts()
        XCTAssertEqual(failedDrafts.map(\.rule), [rule(source.id, .alwaysHidden)])

        let canTerminate = await model.prepareForTermination(commitRelaunch: { false })
        XCTAssertFalse(canTerminate)
        await model.waitForTestingOperations()
        XCTAssertEqual(system.restoredBundles, [bundle])
        XCTAssertEqual(system.visibilityBatches, [[bundle: true]], "The earlier confirmation cannot authorize the failed edit")
        XCTAssertEqual(try choices(defaults).group(bundle: bundle), .alwaysHidden)
        XCTAssertEqual(try savedDrafts(), failedDrafts)
        XCTAssertEqual(model.trayRetryCount, 1)
        XCTAssertNotNil(model.trayPlacementFailure(id: source.id))

        model.retryTrayPlacement(id: source.id)
        await model.waitForTestingOperations()
        XCTAssertEqual(system.visibilityBatches, [[bundle: true], [bundle: true]])
        XCTAssertEqual(model.trayPlacementGroup(id: source.id), .alwaysHidden)
        XCTAssertNil(model.trayPlacementFailure(id: source.id))
        XCTAssertEqual(model.trayPlacementOutstandingCount, 0)
        XCTAssertTrue(try savedDrafts().isEmpty)
    }

    @MainActor
    func testDisplayChangeDuringReconnectSchedulesRecoveryAndRetries() async throws {
        let suite = "dev.hdh.MenuTidy.tests.display-reconnect.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "hasCompletedSetup")
        defaults.set(false, forKey: "startupApplyPending")
        defaults.set(false, forKey: "periodicApplyPending")
        defaults.set(try JSONEncoder().encode(NativeTrayChoices(existing: [bundle: .collapsible])), forKey: "nativeTrayChoices.v1")
        let original = rule("session:display-reconnect", .visible)
        let system = environment([original])
        system.nativeAssessmentAuthoritative = true
        system.runningBundles = [bundle]
        system.uptime = 100
        let model = MenuTidyModel(testing: system, defaults: defaults)
        defer {
            system.beforeScan = nil
            model.stop()
        }
        var scans = 0
        system.beforeScan = {
            scans += 1
            guard scans == 2 else { return }
            await MainActor.run { model.screenLayoutDidChange() }
        }

        model.refreshMenuItems()
        await model.waitForTestingOperations()
        XCTAssertTrue(try XCTUnwrap(model.managementItems.first).isPending)
        XCTAssertNotNil(system.maintenanceTimer)
        XCTAssertTrue(system.hiddenBundles.isEmpty)
        XCTAssertNil(model.managementError)
        system.beforeScan = nil
        system.uptime = 102
        try XCTUnwrap(system.maintenanceTimer).fire()
        await model.waitForTestingOperations()

        XCTAssertFalse(system.failNextNativeAssessmentActivation)
        XCTAssertEqual(model.trayPlacementOutstandingCount, 0)
        XCTAssertEqual(system.hiddenBundles, [bundle])
        XCTAssertFalse(try XCTUnwrap(model.managementItems.first).isPending)
        XCTAssertNil(model.trayPlacementFailure(id: original.id))
        XCTAssertNotNil(system.maintenanceTimer)
        system.uptime = 202
        try XCTUnwrap(system.maintenanceTimer).fire()
        await model.waitForTestingOperations()
        XCTAssertEqual(system.displayAssessmentRefreshes, 2)
    }

    @MainActor
    func testForgettingNativeChoiceAlsoRemovesLegacyRulesThatWouldReviveOnRestart() async throws {
        let suite = "dev.hdh.MenuTidy.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        try save([rule("item:old", .alwaysHidden)], to: defaults)
        let other = "org.example.Unrelated"
        defaults.set(try JSONEncoder().encode(NativeTrayChoices(existing: [bundle: .visible, other: .collapsible])),
            forKey: "nativeTrayChoices.v1")
        let model = MenuTidyModel(testing: MenuTidyTestEnvironment(), defaults: defaults)
        let row = try XCTUnwrap(model.items.first { $0.bundleIdentifier == bundle })
        XCTAssertEqual(row.group, .visible, "Offline presentation must show newer native intent.")
        model.forgetItem(id: row.id)
        model.stop()
        let relaunched = MenuTidyModel(testing: MenuTidyTestEnvironment(), defaults: defaults)
        defer { relaunched.stop() }
        XCTAssertFalse(relaunched.items.contains { $0.bundleIdentifier == bundle })
        XCTAssertNil(try choices(defaults).group(bundle: bundle))
        XCTAssertEqual(try choices(defaults).group(bundle: other), .collapsible)
    }

    @MainActor
    func testTransientAssessmentActivationFailureDoesNotBlockPendingVisibility() async throws {
        let suite = "dev.hdh.MenuTidy.tests.native-assessment-retry.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "hasCompletedSetup")
        defaults.set(false, forKey: "startupApplyPending")
        defaults.set(false, forKey: "periodicApplyPending")
        defaults.set(try JSONEncoder().encode(NativeTrayChoices(existing: [bundle: .collapsible])),
            forKey: "nativeTrayChoices.v1")
        let system = environment([rule("session:transient-assessment", .visible)])
        system.failNextNativeAssessmentActivation = true
        let model = MenuTidyModel(testing: system, defaults: defaults)
        defer { model.stop() }

        model.refreshMenuItems()
        await model.waitForTestingOperations()
        XCTAssertNil(model.positionRecoveryMessage)
        XCTAssertTrue(model.trayPlacementSelectionAllowed)
        XCTAssertTrue(model.nativeAssessmentActivationPending)
        XCTAssertFalse(system.failNextNativeAssessmentActivation)
        XCTAssertEqual(system.hiddenBundles, [bundle])

        model.refreshMenuItems()
        await model.waitForTestingOperations()
        XCTAssertNil(model.positionRecoveryMessage)
        XCTAssertTrue(model.nativeAssessmentActivationPending)
        XCTAssertEqual(system.hiddenBundles, [bundle])
    }

}
