import ApplicationServices
import Foundation
import MenuTidyCore
import XCTest
@testable import MenuTidy

final class MenuBarStartupInventoryTests: XCTestCase {
    typealias Source = MenuBarStartupSources.Source
    typealias Item = MenuBarStartupInventory.Item
    let owner = MenuBarOwner(pid: 41003, bundleIdentifier: "org.example.TestMenu", name: "Test", launchTime: 42)
    let reference = AXUIElementCreateApplication(41003)

    func testOnlyEligibleDirectSourcesBecomeGeometrylessRows() throws {
        var inventory = MenuBarStartupInventory()
        var snapshots: [String: MenuBarItemSnapshot] = [:]
        let batch = sources([nil])
        XCTAssertEqual(inventory.merge(batch, eligible: [], into: &snapshots), 0)
        XCTAssertTrue(inventory.isEmpty)
        XCTAssertEqual(inventory.merge(batch, eligible: [owner.pid], into: &snapshots), 1)
        let item = try XCTUnwrap(inventory.items[owner.pid])
        let row = try XCTUnwrap(snapshots[item.snapshot.id])
        XCTAssertEqual(row.frame, .zero)
        XCTAssertFalse(row.hasReliableGeometry)
        XCTAssertTrue(row.startupObservation)
        XCTAssertTrue(row.id.hasPrefix("session:\(owner.pid):"))
        XCTAssertFalse(row.persistentIdentity)
        XCTAssertNil(row.ownIdentifier)
        XCTAssertTrue(row.canMove)
        XCTAssertEqual(inventory.merge(batch, eligible: [owner.pid], into: &snapshots), 0)
        XCTAssertEqual(snapshots.count, 1)
    }

    func testStableIdentifierCannotOverwriteAnObservedRowOrClaimAProtectedControl() throws {
        var inventory = MenuBarStartupInventory()
        var snapshots: [String: MenuBarItemSnapshot] = [:]
        for key in ["com.apple.menuextra.clock", "com.apple.menuextra.controlcenter"] {
            XCTAssertEqual(inventory.merge(sources([key]), eligible: [owner.pid], into: &snapshots), 0)
        }
        let id = try XCTUnwrap(MenuItemIdentity.persistentID(bundleIdentifier: owner.bundleIdentifier,
            accessibilityIdentifier: "item", occurrenceCount: 1))
        XCTAssertEqual(inventory.merge(sources(["item"]), eligible: [owner.pid], into: &snapshots), 1)
        XCTAssertTrue(try XCTUnwrap(snapshots[id]).persistentIdentity)
        var other = MenuBarStartupInventory()
        XCTAssertEqual(other.merge(sources(["item"]), eligible: [owner.pid], into: &snapshots), 0)
        XCTAssertTrue(other.isEmpty)
    }

    func testFreshSelectionRequiresOnePositiveReadForEveryTap() throws {
        let pending = try makeItem()
        let live = fresh(pending)
        XCTAssertFalse(pending.authorizes(pending, matches: 1, sourceCount: 1, ownerCount: 1, denied: false))
        for selected in [pending, live] {
            XCTAssertTrue(selected.authorizes(live, matches: 1, sourceCount: 1, ownerCount: 1, denied: false))
            XCTAssertFalse(selected.authorizes(live, matches: 0, sourceCount: 0, ownerCount: 1, denied: false))
            XCTAssertFalse(selected.authorizes(live, matches: 1, sourceCount: 1, ownerCount: 1, denied: true))
            XCTAssertFalse(selected.authorizes(live, matches: 2, sourceCount: 2, ownerCount: 1, denied: false))
            let differentObject = fresh(pending, element: AXUIElementCreateSystemWide())
            XCTAssertFalse(selected.authorizes(differentObject, matches: 1, sourceCount: 1, ownerCount: 1, denied: false))
        }
        // A new sibling invalidates the initial singleton handoff. Once the
        // exact live source has been selected it can coexist with a helper.
        XCTAssertFalse(pending.authorizes(live, matches: 1, sourceCount: 2, ownerCount: 1, denied: false))
        XCTAssertFalse(pending.authorizes(live, matches: 1, sourceCount: 1, ownerCount: 2, denied: false))
        XCTAssertTrue(live.authorizes(live, matches: 1, sourceCount: 2, ownerCount: 2, denied: false))
    }

    func testSessionToStableUpgradeNeedsExactObjectAndProcessLifetime() throws {
        let pending = try makeItem()
        let identified = try makeItem(identifier: "item")
        let same = fresh(identified)
        XCTAssertTrue(pending.authorizes(same, matches: 1, sourceCount: 1, ownerCount: 1, denied: false))
        let alternate = try makeItem(identifier: "other")
        XCTAssertFalse(identified.authorizes(fresh(alternate), matches: 1, sourceCount: 1, ownerCount: 1, denied: false))
        for changed in [
            MenuBarOwner(pid: owner.pid + 1, bundleIdentifier: owner.bundleIdentifier, name: owner.name, launchTime: 42),
            MenuBarOwner(pid: owner.pid, bundleIdentifier: "org.example.Other", name: owner.name, launchTime: 42),
            MenuBarOwner(pid: owner.pid, bundleIdentifier: owner.bundleIdentifier, name: owner.name, launchTime: 43)
        ] {
            XCTAssertFalse(pending.authorizes(fresh(identified, owner: changed),
                matches: 1, sourceCount: 1, ownerCount: 1, denied: false))
        }
    }

    func testRetainedReferenceExpiresOnConflictAndEpochGuardSurvivesRebinding() throws {
        let bundle = try XCTUnwrap(owner.bundleIdentifier)
        for reason in ["denied", "visible", "sibling", "fresh"] {
            var inventory = MenuBarStartupInventory()
            var snapshots: [String: MenuBarItemSnapshot] = [:]
            XCTAssertEqual(inventory.merge(sources([nil]), eligible: [owner.pid], into: &snapshots), 1)
            inventory.prune(owners: [owner], denied: [], freshBundles: [], hidden: [bundle])
            XCTAssertEqual(inventory.items.count, 1)
            let sibling = MenuBarOwner(pid: 41004, bundleIdentifier: bundle, name: "Other", launchTime: 43)
            inventory.prune(owners: reason == "sibling" ? [owner, sibling] : [owner],
                denied: reason == "denied" ? [owner.pid] : [],
                freshBundles: reason == "fresh" ? [bundle] : [], hidden: reason == "visible" ? [] : [bundle])
            XCTAssertTrue(inventory.items.isEmpty, reason)
            XCTAssertTrue(inventory.requiresFreshAction(owner), reason)
            let replacement = MenuBarOwner(pid: owner.pid, bundleIdentifier: bundle, name: owner.name, launchTime: 43)
            inventory.prune(owners: [replacement], denied: [], freshBundles: [], hidden: [bundle])
            XCTAssertTrue(inventory.isEmpty)
            XCTAssertFalse(inventory.requiresFreshAction(replacement))
        }
    }

    func testHelperSuspendsSelectionAndOnlyTheSameUndeniedOwnerCanResume() throws {
        let bundle = try XCTUnwrap(owner.bundleIdentifier)
        let sibling = MenuBarOwner(pid: owner.pid + 1, bundleIdentifier: bundle, name: "Helper", launchTime: 45)
        let replacement = MenuBarOwner(pid: owner.pid, bundleIdentifier: bundle, name: "New", launchTime: 50)
        for change in ["none", "fresh", "denied", "replacement", "visible", "gone"] {
            var inventory = MenuBarStartupInventory()
            var rows: [String: MenuBarItemSnapshot] = [:]
            XCTAssertEqual(inventory.merge(sources([nil]), eligible: [owner.pid], into: &rows), 1)
            let id = try XCTUnwrap(rows.keys.first)
            inventory.prune(owners: [owner, sibling], denied: [], freshBundles: [], hidden: [bundle])
            XCTAssertTrue(inventory.items.isEmpty)
            XCTAssertEqual(inventory.retainedIDs, [id])
            XCTAssertFalse(inventory.requiresFreshAction(sibling))
            inventory.prune(owners: change == "gone" ? [sibling] : [change == "replacement" ? replacement : owner, sibling],
                denied: change == "denied" ? [owner.pid] : [], freshBundles: change == "fresh" ? [bundle] : [],
                hidden: change == "visible" ? [] : [bundle])
            inventory.prune(owners: [owner], denied: [], freshBundles: [], hidden: [bundle])
            if change == "none" {
                let returned = try XCTUnwrap(inventory.items[owner.pid])
                XCTAssertEqual(returned.snapshot.id, id)
                XCTAssertTrue(returned.matches(owner: owner, element: reference))
            } else {
                XCTAssertTrue(inventory.retainedIDs.isEmpty, change)
                XCTAssertTrue(inventory.items.isEmpty, change)
            }
        }
    }

    func testTemporaryRevealRemovesSelectionWhileWaitingForAFreshSource() throws {
        let bundle = try XCTUnwrap(owner.bundleIdentifier)
        var inventory = MenuBarStartupInventory()
        var rows: [String: MenuBarItemSnapshot] = [:]
        XCTAssertEqual(inventory.merge(sources([nil]), eligible: [owner.pid], into: &rows), 1)
        let id = try XCTUnwrap(rows.keys.first)
        inventory.prune(owners: [owner], denied: [], freshBundles: [], hidden: [], temporarilyRevealed: [bundle])
        XCTAssertTrue(inventory.items.isEmpty)
        XCTAssertEqual(inventory.retainedIDs, [id])
        inventory.prune(owners: [owner], denied: [], freshBundles: [], hidden: [bundle])
        XCTAssertEqual(inventory.items[owner.pid]?.snapshot.id, id)
        inventory.prune(owners: [owner], denied: [owner.pid], freshBundles: [], hidden: [], temporarilyRevealed: [bundle])
        inventory.prune(owners: [owner], denied: [], freshBundles: [], hidden: [bundle])
        XCTAssertTrue(inventory.items.isEmpty)
        XCTAssertTrue(inventory.retainedIDs.isEmpty)
    }

    private func sources(_ ids: [String?]) -> MenuBarStartupSources {
        .init(sources: ids.map { Source(owner: owner, element: reference, identifier: $0) },
              attemptedCount: ids.count, deniedCount: 0)
    }

    private func makeItem(identifier: String? = nil) throws -> Item {
        var inventory = MenuBarStartupInventory()
        var snapshots: [String: MenuBarItemSnapshot] = [:]
        XCTAssertEqual(inventory.merge(sources([identifier]), eligible: [owner.pid], into: &snapshots), 1)
        return try XCTUnwrap(inventory.items[owner.pid])
    }

    private func fresh(_ item: Item, owner: MenuBarOwner? = nil, element: AXUIElement? = nil) -> Item {
        var row = item.snapshot
        row.startupObservation = false
        return Item(source: Source(owner: owner ?? item.source.owner, element: element ?? item.source.element,
            identifier: item.source.identifier), snapshot: row)
    }
}
