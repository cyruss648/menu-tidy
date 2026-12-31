import Darwin
import Foundation
import MenuTidyCore

/// Early extras can supply identity only. A later scan must positively report
/// no value for that root after hiding, never just omit the owner or fail.
enum StartupSourceContinuity {
    static func eligiblePIDs(captured: [MenuBarOwner], current: [MenuBarOwner],
                             confirmedHidden: Set<String>, noValuePIDs: Set<pid_t>,
                             deniedPIDs: Set<pid_t>, freshBundles: Set<String>,
                             elapsed: TimeInterval, cancelled: Bool) -> Set<pid_t> {
        guard !cancelled, elapsed.isFinite, (0...3).contains(elapsed),
              !noValuePIDs.isEmpty, !confirmedHidden.isEmpty,
              !captured.isEmpty, !current.isEmpty else { return [] }

        let before = uniqueOwners(captured)
        let after = uniqueOwners(current)
        var eligible = Set<pid_t>()
        for pid in noValuePIDs where pid > 0 && !deniedPIDs.contains(pid) {
            guard let original = before[pid], let live = after[pid],
                  let bundle = original.bundleIdentifier, live.bundleIdentifier == bundle,
                  original.launchTime.isFinite, original.launchTime > 0,
                  original.launchTime == live.launchTime,
                  confirmedHidden.contains(bundle), !freshBundles.contains(bundle),
                  NativeTrayChoices.acceptsObserved(bundle: bundle) else { continue }
            eligible.insert(pid)
        }
        return eligible
    }

    private static func uniqueOwners(_ owners: [MenuBarOwner]) -> [pid_t: MenuBarOwner] {
        // Count before validating. Even a sibling with missing process
        // metadata makes an application-wide handoff ambiguous.
        var pidCounts: [pid_t: Int] = [:]
        var bundleCounts: [String: Int] = [:]
        for owner in owners {
            pidCounts[owner.pid, default: 0] += 1
            if let bundle = owner.bundleIdentifier { bundleCounts[bundle, default: 0] += 1 }
        }
        var unique: [pid_t: MenuBarOwner] = [:]
        for owner in owners {
            guard pidCounts[owner.pid] == 1, let bundle = owner.bundleIdentifier,
                  bundleCounts[bundle] == 1 else { continue }
            unique[owner.pid] = owner
        }
        return unique
    }
}

// A positive, one-shot readiness observation can end the settling wait.
// It never supplies a row or a menu action. The full scan still follows.
struct StartupReleaseReadiness: Sendable {
    let committedAt: TimeInterval
    let observedAt: TimeInterval
    let sources: [MenuBarOwner]

    func matches(committed: TimeInterval, now: TimeInterval,
                 released: Set<String>, owners: [MenuBarOwner]) -> Bool {
        guard committedAt == committed, committed.isFinite, committed >= 0, observedAt >= committed,
              (0...0.25).contains(now - observedAt), !released.isEmpty,
              sources.count == released.count, Set(sources.compactMap(\.bundleIdentifier)) == released else { return false }
        let current = MenuBarStartupSources.targets(owners: owners, hiddenBundles: released)
        guard current.count == released.count else { return false }
        return sources.allSatisfy { source in
            current.contains {
                $0.pid == source.pid && $0.launchTime == source.launchTime &&
                    $0.bundleIdentifier == source.bundleIdentifier
            }
        }
    }
}
