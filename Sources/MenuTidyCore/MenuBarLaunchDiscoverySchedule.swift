import Foundation

/// Launch notifications can arrive before an application creates its status
/// item. Retry only reads for an exact process lifetime. Ordinary launches use
/// a bounded window; startup recovery may opt into a low-frequency persistent
/// retry until the live process is observed or exits.
public struct MenuBarLaunchDiscoverySchedule<Owner: Hashable & Sendable>: Sendable {
    private var attempts: [Owner: [TimeInterval]] = [:]
    private var backgroundAttempts: [Owner: [TimeInterval]] = [:]
    private var backgroundNotBefore = -TimeInterval.infinity
    private var dueOwners: Set<Owner> = []
    private var persistentAttempts: [Owner: TimeInterval] = [:]
    public let persistentRetryInterval: TimeInterval

    public init(persistentRetryInterval: TimeInterval = 60) {
        self.persistentRetryInterval = persistentRetryInterval.isFinite && persistentRetryInterval > 0
            ? persistentRetryInterval : 60
    }

    public mutating func register(_ owner: Owner, at now: TimeInterval) {
        guard now.isFinite, attempts[owner] == nil else { return }
        backgroundAttempts[owner] = nil
        attempts[owner] = [1, 3, 7, 15].map { now + $0 }
    }

    /// An unrecognized process may be a short-lived helper. Wait for it to
    /// survive startup, then share a scan across launches. New arrivals never
    /// postpone an older owner's deadline, even under continuous churn.
    public mutating func registerBackground(_ owner: Owner, at now: TimeInterval) {
        guard now.isFinite, backgroundAttempts[owner] == nil,
              attempts[owner] == nil, persistentAttempts[owner] == nil else { return }
        backgroundAttempts[owner] = [now + 5, now + 15]
    }

    /// Keep a startup owner in the discovery priority set after the bounded
    /// launch window. Re-registering the same process lifetime never moves its
    /// deadline forward.
    public mutating func registerPersistent(_ owner: Owner, at now: TimeInterval,
                                            initialDelay: TimeInterval = 30) {
        guard now.isFinite, persistentAttempts[owner] == nil else { return }
        let delay = initialDelay.isFinite && initialDelay > 0 ? initialDelay : persistentRetryInterval
        persistentAttempts[owner] = now + delay
    }

    /// A launch notification can precede the workspace inventory. Only its
    /// bounded retries can bridge that gap, never a persistent retry alone.
    public var pendingLaunches: Set<Owner> {
        Set(attempts.keys).union(backgroundAttempts.keys)
    }

    public var targets: Set<Owner> { pendingLaunches.union(persistentAttempts.keys) }

    /// Consuming the final deadline removes the retry but that owner still
    /// needs a place in the scan, even when the ordinary discovery batch is full.
    public mutating func takeScanPriority() -> Set<Owner> {
        defer { dueOwners.removeAll() }
        // Background arrivals still in their grace period can participate
        // in ordinary discovery but must not bypass its batch limit.
        return Set(attempts.keys).union(persistentAttempts.keys).union(dueOwners)
    }

    public var nextAttemptAt: TimeInterval? {
        let background = backgroundAttempts.values.compactMap(\.first).min().map { max($0, backgroundNotBefore) }
        return [attempts.values.compactMap(\.first).min(), persistentAttempts.values.min(), background]
            .compactMap { $0 }.min()
    }

    public mutating func consumeDue(at now: TimeInterval) -> Bool {
        guard now.isFinite else { return false }
        dueOwners = Self.consume(&attempts, at: now)
        if now >= backgroundNotBefore {
            let batch = Self.consume(&backgroundAttempts, at: now)
            if !batch.isEmpty {
                dueOwners.formUnion(batch)
                backgroundNotBefore = now + 30
            }
        }
        for (owner, deadline) in persistentAttempts where deadline <= now {
            dueOwners.insert(owner)
            persistentAttempts[owner] = now + persistentRetryInterval
        }
        return !dueOwners.isEmpty
    }

    private static func consume(_ attempts: inout [Owner: [TimeInterval]], at now: TimeInterval) -> Set<Owner> {
        var due: Set<Owner> = []
        for (owner, deadlines) in attempts {
            guard let first = deadlines.first, first <= now else { continue }
            due.insert(owner)
            let remaining = deadlines.filter { $0 > now }
            attempts[owner] = remaining.isEmpty ? nil : remaining
        }
        return due
    }

    public mutating func reconcile(current: Set<Owner>, observed: Set<Owner>) {
        dueOwners.formIntersection(current)
        dueOwners.subtract(observed)
        attempts = attempts.filter { current.contains($0.key) && !observed.contains($0.key) }
        backgroundAttempts = backgroundAttempts.filter { current.contains($0.key) && !observed.contains($0.key) }
        persistentAttempts = persistentAttempts.filter {
            current.contains($0.key) && !observed.contains($0.key)
        }
    }
}
