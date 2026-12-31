import ApplicationServices
import Foundation
import MenuTidyCore

// Keep the launch-only observations outside the scanner's action table.
// In particular, never ask a retained reference for actions or geometry.
struct MenuBarStartupInventory {
    struct Item {
        let source: MenuBarStartupSources.Source
        let snapshot: MenuBarItemSnapshot

        func matches(owner: MenuBarOwner, element: AXUIElement) -> Bool {
            owner.pid == source.owner.pid && owner.bundleIdentifier == source.owner.bundleIdentifier &&
                owner.launchTime == source.owner.launchTime && CFEqual(source.element, element)
        }

        // An explicit reveal can expose an identifier that was previously
        // available only on a descendant. An upgrade is safe only for the
        // same freshly observed object. Never infer it from the bundle.
        func authorizes(_ fresh: Item, matches matchCount: Int, sourceCount: Int,
                        ownerCount: Int, denied: Bool) -> Bool {
            guard !denied, matchCount == 1, sourceCount >= 1, ownerCount >= 1, fresh.snapshot.canMove,
                  !fresh.snapshot.startupObservation,
                  fresh.snapshot.ownIdentifier == nil, matches(owner: fresh.source.owner, element: fresh.source.element)
            else { return false }
            if snapshot.startupObservation, sourceCount != 1 || ownerCount != 1 { return false }
            return snapshot.id == fresh.snapshot.id || (!snapshot.persistentIdentity && fresh.snapshot.persistentIdentity)
        }
    }

    private(set) var items: [pid_t: Item] = [:]
    private var suspended: [pid_t: Item] = [:]
    private var restoredOwners: [pid_t: MenuBarOwner] = [:]

    var isEmpty: Bool { restoredOwners.isEmpty }
    var retainedIDs: Set<String> {
        Set(items.values.map(\.snapshot.id)).union(suspended.values.map(\.snapshot.id))
    }

    func requiresFreshAction(_ owner: MenuBarOwner) -> Bool {
        guard let original = restoredOwners[owner.pid] else { return false }
        return original.bundleIdentifier == owner.bundleIdentifier && original.launchTime == owner.launchTime
    }

    mutating func merge(_ batch: MenuBarStartupSources, eligible: Set<pid_t>,
                        into snapshots: inout [String: MenuBarItemSnapshot]) -> Int {
        var added = 0
        for source in batch.sources {
            let owner = source.owner
            guard eligible.contains(owner.pid), let bundle = owner.bundleIdentifier,
                  source.identifier != "com.apple.menuextra.clock",
                  source.identifier != "com.apple.menuextra.controlcenter" else { continue }
            let persistent = MenuItemIdentity.persistentID(bundleIdentifier: bundle,
                accessibilityIdentifier: source.identifier, occurrenceCount: 1)
            let id = persistent ?? "session:\(owner.pid):\(UUID().uuidString)"
            guard snapshots[id] == nil, items[owner.pid] == nil else { continue }
            let snapshot = MenuBarItemSnapshot(id: id, processIdentifier: owner.pid, name: owner.name,
                ownerName: owner.name, bundleIdentifier: bundle, frame: .zero,
                hasReliableGeometry: false, canMove: true,
                detail: persistent == nil ? LocalizedMessage("没有稳定标识，仅在本次运行中记住此图标的分类") : "",
                persistentIdentity: persistent != nil, ownIdentifier: nil,
                presentationIdentity: MenuBarItemPresentationIdentity.resolve(bundleIdentifier: bundle,
                    accessibilityIdentifier: source.identifier, observedApplication: true), startupObservation: true)
            items[owner.pid] = Item(source: source, snapshot: snapshot)
            restoredOwners[owner.pid] = owner
            snapshots[id] = snapshot
            added += 1
        }
        return added
    }

    mutating func prune(owners: [MenuBarOwner], denied: Set<pid_t>, freshBundles: Set<String>,
                        hidden: Set<String>, temporarilyRevealed: Set<String> = []) {
        guard !isEmpty else { return }
        // Keep only an owner epoch (no AX object) after a fresh read. Every
        // later tap on that owner must obtain its own positive read again.
        var live = Set<pid_t>()
        for owner in owners where requiresFreshAction(owner) { live.insert(owner.pid) }
        restoredOwners = restoredOwners.filter { live.contains($0.key) }
        guard !items.isEmpty || !suspended.isEmpty else { return }
        let byPID = Dictionary(grouping: owners, by: \.pid)
        let byBundle = Dictionary(grouping: owners, by: \.bundleIdentifier)
        let previous = items.merging(suspended) { current, _ in current }
        items.removeAll(keepingCapacity: true)
        suspended.removeAll(keepingCapacity: true)
        for (pid, item) in previous {
            let owner = item.source.owner
            guard let bundle = owner.bundleIdentifier, hidden.contains(bundle) || temporarilyRevealed.contains(bundle),
                  !denied.contains(pid),
                  !freshBundles.contains(bundle), byPID[pid]?.count == 1,
                  let current = byPID[pid]?.first, current.bundleIdentifier == bundle,
                  current.launchTime == owner.launchTime else { continue }
            // A short-lived helper cannot receive a tap or permanently
            // erase the original hidden item. Keep it out of selection.
            if byBundle[bundle]?.count == 1, !temporarilyRevealed.contains(bundle) { items[pid] = item }
            else { suspended[pid] = item }
        }
    }
}
