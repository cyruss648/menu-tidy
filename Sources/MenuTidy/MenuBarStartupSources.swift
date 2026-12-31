import AppKit
import ApplicationServices
import MenuTidyCore

/// A single, actor-local inventory taken while the startup assessment is
/// activating. No geometry, action authority or cross-process cache is stored.
struct MenuBarStartupSources {
    struct Source {
        let owner: MenuBarOwner
        let element: AXUIElement
        let identifier: String?
    }

    let sources: [Source]
    let attemptedCount: Int
    let deniedCount: Int

    // Check uniqueness across the full workspace before splitting work.
    // An unresolved sibling must not disappear at a worker boundary.
    static func targets(owners: [MenuBarOwner], hiddenBundles: Set<String>) -> [MenuBarOwner] {
        let byBundle = Dictionary(grouping: owners, by: \.bundleIdentifier)
        let byPID = Dictionary(grouping: owners, by: \.pid)
        let ownPID = ProcessInfo.processInfo.processIdentifier
        return owners.filter { owner in
            guard owner.pid > 0, owner.pid != ownPID, byPID[owner.pid]?.count == 1,
                  owner.launchTime.isFinite, owner.launchTime > 0,
                  let bundle = owner.bundleIdentifier, hiddenBundles.contains(bundle),
                  byBundle[bundle]?.count == 1, NativeTrayChoices.acceptsObserved(bundle: bundle) else { return false }
            return true
        }
    }

    static func capture(owners: [MenuBarOwner], hiddenBundles: Set<String>, deadline: TimeInterval) -> Self {
        guard !Thread.isMainThread else { return Self(sources: [], attemptedCount: 0, deniedCount: 0) }
        let result = capture(owners: owners, hiddenBundles: hiddenBundles, deadline: deadline, reader: Reader(
            now: { ProcessInfo.processInfo.systemUptime },
            cancelled: { Task.isCancelled },
            trusted: { AXIsProcessTrusted() },
            current: { owner in
                guard let app = NSRunningApplication(processIdentifier: owner.pid), !app.isTerminated,
                      app.bundleIdentifier == owner.bundleIdentifier else { return false }
                return MenuBarProcessIdentity.launchTime(for: app) == owner.launchTime
            },
            pid: { node in
                var pid: pid_t = 0
                return AXUIElementGetPid(node, &pid) == .success ? pid : nil
            },
            copy: { pid, node, attributes, timeout in
                let target = node ?? AXUIElementCreateApplication(pid)
                let configured = AXUIElementSetMessagingTimeout(target, timeout)
                guard configured == .success else { return (configured, []) }
                var values: CFArray?
                let status = AXUIElementCopyMultipleAttributeValues(target, attributes as CFArray, [], &values)
                return (status, (values as? [CFTypeRef]) ?? [])
            }))
        // The timeout is local to the actual AX object. The retained child
        // must not carry the startup budget into later tray interactions.
        let retained = result.sources.filter { AXUIElementSetMessagingTimeout($0.element, 0.12) == .success }
        return Self(sources: retained, attemptedCount: result.attemptedCount, deniedCount: result.deniedCount)
    }

    struct Reader {
        let now: () -> TimeInterval
        let cancelled: () -> Bool
        let trusted: () -> Bool
        let current: (MenuBarOwner) -> Bool
        let pid: (AXUIElement) -> pid_t?
        let copy: (pid_t, AXUIElement?, [String], Float) -> (AXError, [CFTypeRef])
    }

    static func capture(owners: [MenuBarOwner], hiddenBundles: Set<String>, deadline: TimeInterval,
                        reader: Reader) -> Self {
        var sources: [Source] = []
        var attempted = 0
        var denied = 0
        func hasTime() -> Bool { !reader.cancelled() && reader.now() < deadline }
        guard deadline.isFinite, !hiddenBundles.isEmpty, !owners.isEmpty, hasTime(), reader.trusted() else {
            return Self(sources: [], attemptedCount: 0, deniedCount: 0)
        }
        // Three messages per owner. A slow process cannot get a fresh budget
        // at each level or leave its descendants on the system default.
        func pair(_ pid: pid_t, _ node: AXUIElement?, _ first: String, _ second: String)
            -> (CFTypeRef, CFTypeRef?)? {
            let remaining = deadline - reader.now()
            guard !reader.cancelled(), remaining > 0, remaining.isFinite else { return nil }
            // The first IPC includes target authorization and is markedly
            // slower than reads from an established connection.
            let timeout = Float(min(node == nil ? 0.055 : 0.006, remaining)).nextDown
            guard timeout > 0 else { return nil }
            if node == nil { attempted += 1 }
            let (status, values) = reader.copy(pid, node, [first, second], timeout)
            if status == .apiDisabled || values.contains(where: { attributeError($0) == .apiDisabled }) {
                denied += 1
                return nil
            }
            guard hasTime(), status == .success, values.count == 2, attributeError(values[0]) == nil else { return nil }
            // Some extras report generic failure solely for the optional
            // identifier despite a successful role read. The ordinary walk
            // likewise gives these a session ID. Never relax the root check.
            if let error = attributeError(values[1]) {
                guard error == .attributeUnsupported || error == .noValue ||
                    (second == kAXIdentifierAttribute && error == .failure) else { return nil }
                return (values[0], nil)
            }
            return (values[0], values[1])
        }

        for owner in targets(owners: owners, hiddenBundles: hiddenBundles) {
            // This is speculative. A denial can be the start of a wider
            // access failure. Leave all subsequent reads to normal discovery.
            guard denied == 0, hasTime() else { break }
            guard let bundle = owner.bundleIdentifier, reader.current(owner),
                  let (root, menu) = pair(owner.pid, nil, kAXExtrasMenuBarAttribute, kAXMenuBarAttribute),
                  let extras = element(root), reader.pid(extras) == owner.pid else { continue }
            if let menu {
                guard let ordinary = element(menu), !CFEqual(ordinary, extras) else { continue }
            }
            // Check raw cardinality before any type filtering. Dropping an
            // invalid child could turn an ambiguous root into a singleton.
            guard let (role, raw) = pair(owner.pid, extras, kAXRoleAttribute, kAXChildrenAttribute),
                  role as? String == kAXMenuBarRole, let children = raw as? [CFTypeRef],
                  children.count == 1, let child = element(children[0]), !CFEqual(child, extras),
                  let pid = reader.pid(child), pid == owner.pid,
                  let (type, identifier) = pair(owner.pid, child, kAXRoleAttribute, kAXIdentifierAttribute),
                  let childRole = type as? String,
                  HiddenApplicationInventoryPolicy.accepts(isApplicationExtras: true, depth: 1, role: childRole,
                    ownerPID: pid, rootPID: owner.pid, launchTime: owner.launchTime,
                    bundleIdentifier: bundle, hiddenApplicationBundles: hiddenBundles),
                  reader.current(owner), hasTime() else { continue }
            var stableID: String?
            if let identifier {
                guard let value = identifier as? String else { continue }
                if !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { stableID = value }
            }
            sources.append(Source(owner: owner, element: child, identifier: stableID))
        }
        if reader.cancelled() || (!sources.isEmpty && !reader.trusted()) { sources.removeAll() }
        return Self(sources: sources, attemptedCount: attempted, deniedCount: denied)
    }

    private static func element(_ value: CFTypeRef) -> AXUIElement? {
        guard CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return unsafeDowncast(value, to: AXUIElement.self)
    }

    // A successful batch may contain per-attribute errors or CFNull.
    private static func attributeError(_ value: CFTypeRef) -> AXError? {
        if CFGetTypeID(value) == CFNullGetTypeID() { return .noValue }
        guard CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        let box = unsafeDowncast(value, to: AXValue.self)
        var error = AXError.failure
        guard AXValueGetType(box) == .axError, AXValueGetValue(box, .axError, &error) else { return .illegalArgument }
        return error
    }
}
