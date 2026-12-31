import AppKit
import Darwin
import Foundation
import MenuTidyCore
import OSLog

/// The process-local ownership state that backs the macOS assessment.
///
/// Keeping this transition independent from the private framework makes it
/// possible to verify that a removed persistent choice cannot leave a stale
/// bundle in the managed set. The actual assertion lifecycle remains owned by
/// `NativeMenuBarAssessmentStore`.
struct NativeMenuBarAssessmentOwnership: Equatable {
    var ownedBundles: Set<String>
    var hiddenBundles: Set<String>
    var revealedBundles: Set<String>

    mutating func reconcile(desiredHiddenBundles: Set<String>) {
        revealedBundles.formIntersection(desiredHiddenBundles)
        hiddenBundles = desiredHiddenBundles.subtracting(revealedBundles)
        ownedBundles = desiredHiddenBundles.union(revealedBundles)
    }
}

/// Controls third-party menu bar applications through macOS 27's private
/// MenuBarClientCore assessment allow-list. The assertion is process-owned:
/// releasing it restores the menu bar without touching the user's persistent
/// Menu Bar settings.
///
/// This backend is deliberately application-scoped. MenuBarAgent accepts
/// bundle identifiers, so all status items belonging to one application are
/// shown or hidden together.
@MainActor
final class NativeMenuBarAssessmentStore {
    private static let logger = Logger(subsystem: "dev.hdh.MenuTidy", category: "NativeAssessment")
    private static let frameworkPath = "/System/Library/PrivateFrameworks/MenuBarClientCore.framework/MenuBarClientCore"
    private static let configurationClassName = "MBAssessmentModeConfiguration"
    private static let assertionClassName = "MBAssessmentModeAssertion"
    private static let configurationInitializer = "initWithAllowedSystemItems:allowedBundleIdentifiers:"
    private static let activationSelector = "activateWithConfiguration:completionHandler:"
    private static let invalidationSelector = "invalidate"
    private static let systemOwners: Set<String> = [
        "com.apple.MenuBarAgent", "com.apple.controlcenter", "com.apple.systemuiserver"
    ]

    private struct Failure: LocalizedMessageError {
        let message: LocalizedMessage
        var localizedMessage: LocalizedMessage { message }
    }

    // Both the configuration and the assertion stay on the main actor. Only
    // the error from the framework callback crosses a queue boundary.
    @MainActor
    final class Assertion {
        typealias Completion = @MainActor @Sendable (Error?) -> Void
        let activate: (@escaping Completion) -> Void
        let invalidate: () -> Void
        let invalidateLate: () -> Void

        init(activate: @escaping (@escaping Completion) -> Void, invalidate: @escaping () -> Void,
             invalidateLate: (() -> Void)? = nil) {
            self.activate = activate
            self.invalidate = invalidate
            self.invalidateLate = invalidateLate ?? invalidate
        }
    }

    private let configurationClass: NSObject.Type?
    private let assertionClass: NSObject.Type?
    private let canActivate: Bool
    private let runningBundles: () -> Set<String>
    private let activationTimeout: Duration
    private var assertion: Assertion?
    private var ownership = NativeMenuBarAssessmentOwnership(ownedBundles: [], hiddenBundles: [], revealedBundles: [])
    private var committedHiddenBundles: Set<String> = []
    private(set) var lastPartialReleaseUptime: TimeInterval?
    // Snapshots replace one another. Early workspace arrivals need protection
    // only until the next activation can read NSWorkspace for itself.
    private var observedBundles: Set<String> = []
    private var pendingObservations: Set<String> = []
    // Covers short bursts of 100 helpers without an exit-only update. The
    // 255-byte identifier limit bounds the surplus string payload to 32 KiB.
    private static let idleBundleLimit = 128
    private(set) var allowedBundles: Set<String> = []
    private(set) var lastError: LocalizedMessage?
    var didRecover: (() -> Void)?

    // A synchronous caller can schedule work and await its result later.
    // Cancelling that waiter must never detach an outstanding framework call.
    private var pendingActivation: Task<Void, Error>?
    private var inFlight: (generation: Int, task: Task<Void, Error>)?
    private var queued = false
    // Only the successful replacement that saw the latest force can clear it.
    private var pendingForces = 0
    private var generation = 0
    private var suspended = false
    private struct Retry {
        let generation: Int
        let forces: Int
        let allowed: Set<String>
        let error: Error
        let slow: Bool
        let deadline: ContinuousClock.Instant
        var task: Task<Void, Never>?
    }
    private var retry: Retry?
    private var retryAttempt = 0
    private var retryDelays: [Duration] = [.seconds(1), .seconds(4), .seconds(12)]
    private var recoveryDelay: Duration = .seconds(60)
    private var nextVisibilityRepair = -TimeInterval.infinity

    #if DEBUG
    private var testAssertion: ((Set<String>) throws -> Assertion)?

    init(runningBundles: @escaping () -> Set<String>, timeout: Duration = .seconds(3),
         retryDelays: [Duration]? = nil, recoveryDelay: Duration = .seconds(60),
         makeAssertion: @escaping (Set<String>) throws -> Assertion) {
        self.runningBundles = runningBundles
        activationTimeout = timeout
        if let retryDelays { self.retryDelays = retryDelays }
        self.recoveryDelay = recoveryDelay
        configurationClass = nil
        assertionClass = nil
        canActivate = true
        testAssertion = makeAssertion
    }
    #endif

    init() {
        runningBundles = { Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier)) }
        activationTimeout = .seconds(3)
        _ = dlopen(Self.frameworkPath, RTLD_NOW | RTLD_LOCAL)
        let configurationClass = NSClassFromString(Self.configurationClassName) as? NSObject.Type
        let assertionClass = NSClassFromString(Self.assertionClassName) as? NSObject.Type
        self.configurationClass = configurationClass
        self.assertionClass = assertionClass
        guard let configurationClass, let assertionClass else {
            canActivate = false
            return
        }
        let configurationSelector = NSSelectorFromString(Self.configurationInitializer)
        let activationSelector = NSSelectorFromString(Self.activationSelector)
        let invalidationSelector = NSSelectorFromString(Self.invalidationSelector)
        canActivate = ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 27 &&
            configurationClass.instancesRespond(to: configurationSelector) &&
            assertionClass.instancesRespond(to: activationSelector) &&
            assertionClass.instancesRespond(to: invalidationSelector)
    }

    var isAvailable: Bool { canActivate }
    var isActive: Bool { assertion != nil }
    var managedBundles: Set<String> { ownership.ownedBundles }
    var hiddenBundles: Set<String> { ownership.hiddenBundles }
    var revealedBundles: Set<String> { ownership.revealedBundles }

    func syncDesiredHiddenBundles(_ bundles: Set<String>) {
        guard canActivate else { return }
        let previous = ownership
        ownership.reconcile(desiredHiddenBundles: bundles.filter(Self.isApplicationBundle))
        if managedBundles.isEmpty {
            invalidate()
            return
        }
        guard previous != ownership else { return }
        generation += 1
        if isActive || inFlight != nil { scheduleAssertion() }
    }

    func isManaged(bundle: String) -> Bool { managedBundles.contains(bundle) }
    func isTemporarilyRevealed(bundle: String) -> Bool { revealedBundles.contains(bundle) }
    func isAllowed(bundle: String) -> Bool { !committedHiddenBundles.contains(bundle) }

    var needsRecovery: Bool {
        lastError != nil && !hiddenBundles.isEmpty &&
            (pendingForces > 0 || hiddenBundles != committedHiddenBundles)
    }

    func hasPendingHide(bundle: String) -> Bool {
        lastError != nil && hiddenBundles.contains(bundle) && !committedHiddenBundles.contains(bundle)
    }

    func setSuspended(_ value: Bool) {
        guard suspended != value else { return }
        suspended = value
        if value {
            supersedePendingActivation()
            pendingObservations.removeAll()
        } else if !hiddenBundles.isEmpty {
            scheduleAssertion(force: true)
        }
    }

    func refresh(observedBundles: Set<String>, force: Bool = false) {
        guard canActivate, !suspended, !hiddenBundles.isEmpty else { return }
        updateInventory(observedBundles)
        scheduleAssertion(force: force)
    }

    func admitArrivals(_ bundles: Set<String>) {
        guard canActivate, !suspended, !hiddenBundles.isEmpty else { return }
        pendingObservations.formUnion(bundles.filter(Self.isApplicationBundle))
        scheduleAssertion()
    }

    private func updateInventory(_ bundles: Set<String>) {
        observedBundles = bundles.filter(Self.isApplicationBundle)
        pendingObservations.formUnion(observedBundles)
    }

    /// A failed re-hide still has a visible *committed* state. Once the
    /// short retries end, a verified hit can bring recovery forward, even
    /// if revealing the only hidden application released the assertion.
    func canRepairVisibility(bundle: String, at now: TimeInterval) -> Bool {
        !suspended && inFlight == nil && !queued && retry?.slow != false && revealedBundles.isEmpty &&
            hiddenBundles.contains(bundle) && (committedHiddenBundles.contains(bundle) || hasPendingHide(bundle: bundle)) &&
            now >= nextVisibilityRepair
    }

    func repairConfirmedVisibility(bundle: String, at now: TimeInterval) {
        guard canRepairVisibility(bundle: bundle, at: now) else { return }
        nextVisibilityRepair = now + 60
        Self.logger.notice("assessment reassert=true reason=confirmed-visible")
        scheduleAssertion(force: true)
    }

    /// Stage direct changes locally. A failed replacement must not erase a
    /// previously confirmed choice or roll back a newer request.
    func changeVisibility(_ changes: [String: Bool], observedBundles: Set<String>) async
        -> [String: Result<Void, Error>] {
        guard canActivate else {
            let error = Failure(message: LocalizedMessage("当前 macOS 未提供可用的原生菜单栏隐藏后端。选择已保留。"))
            return changes.mapValues { _ in .failure(error) }
        }
        updateInventory(observedBundles)
        var next = ownership
        for (bundle, hidden) in changes where Self.isApplicationBundle(bundle) {
            next.revealedBundles.remove(bundle)
            if hidden {
                next.ownedBundles.insert(bundle)
                next.hiddenBundles.insert(bundle)
            } else {
                next.ownedBundles.remove(bundle)
                next.hiddenBundles.remove(bundle)
                pendingObservations.insert(bundle)
            }
        }
        do {
            try await replaceOwnership(next)
            return changes.mapValues { _ in .success(()) }
        } catch {
            return changes.mapValues { _ in .failure(error) }
        }
    }

    func temporarilyReveal(bundle: String) async throws {
        guard canActivate, isManaged(bundle: bundle) else {
            throw Failure(message: LocalizedMessage("此应用的隐藏开关不由 Menu Tidy 管理，未改变系统显示设置。"))
        }
        var next = ownership
        next.hiddenBundles.remove(bundle)
        next.revealedBundles.insert(bundle)
        try await replaceOwnership(next)
    }

    func rehide(bundle: String) {
        guard canActivate, isManaged(bundle: bundle) else { return }
        generation += 1
        ownership.revealedBundles.remove(bundle)
        ownership.hiddenBundles.insert(bundle)
        scheduleAssertion()
    }

    func restore(bundle: String) {
        guard isManaged(bundle: bundle) else { return }
        ownership.revealedBundles.remove(bundle)
        ownership.hiddenBundles.remove(bundle)
        ownership.ownedBundles.remove(bundle)
        if hiddenBundles.isEmpty {
            invalidate()
        } else {
            generation += 1
            scheduleAssertion()
        }
    }

    func restoreAll() {
        ownership.reconcile(desiredHiddenBundles: [])
        invalidate()
    }

    func invalidate() {
        supersedePendingActivation()
        pendingObservations.removeAll()
        observedBundles.removeAll()
        pendingForces = 0
        nextVisibilityRepair = -TimeInterval.infinity
        retryAttempt = 0
        releaseAssertion()
        lastError = nil
    }

    private func supersedePendingActivation() {
        generation += 1
        pendingActivation?.cancel()
        pendingActivation = nil
        queued = false
        retry?.task?.cancel()
        retry = nil
    }

    func waitForPendingActivation() async throws {
        while let task = pendingActivation ?? (inFlight?.generation == generation ? inFlight?.task : nil) {
            let request = generation
            let result = await task.result
            if pendingActivation == task {
                pendingActivation = nil
            } else if generation != request {
                // A direct edit can cancel the queued task without publishing
                // a replacement handle. Its outcome is not a confirmed re-hide.
                guard pendingActivation != nil else { throw CancellationError() }
                continue
            }
            // Another waiter can consume the shared handle first. Everyone
            // waiting on this same intent must still receive its error.
            return try result.get()
        }
        // A previous waiter may have consumed the handle during backoff.
        // Only an unfulfilled visibility intent still needs to report failure.
        if let retry, retry.generation == generation, needsRecovery {
            throw retry.error
        }
    }

    static func allowedBundleIdentifiers(ownBundle: String,
                                         observedBundles: Set<String>,
                                         runningBundles: Set<String>,
                                         hiddenBundles: Set<String>,
                                         systemOwners: Set<String> = systemOwners) -> Set<String> {
        let candidates = observedBundles.union(runningBundles).union(systemOwners).union([ownBundle])
        return candidates.subtracting(hiddenBundles).union(systemOwners).union([ownBundle])
    }

    /// Startup recovery must first expose persisted hidden applications so the
    /// accessibility scan can reacquire their new macOS menu-bar identities.
    /// Reapplying the saved assessment before that scan completes hides the
    /// same applications from MenuBarAgent again and makes recovery impossible.
    static func desiredHiddenBundles(persisted: Set<String>,
                                     recovering: Set<String>,
                                     startupRecoveryInProgress: Bool,
                                     assessmentReleased: Bool = true) -> Set<String> {
        guard !startupRecoveryInProgress || !assessmentReleased else { return [] }
        return persisted.subtracting(recovering)
    }

    // Coalesce from the first notification so sustained launch/exit traffic
    // cannot postpone the update indefinitely. Read the latest intent only
    // after the preceding activation has finished, including its cleanup.
    private func scheduleAssertion(force: Bool = false) {
        guard canActivate, !suspended else { return }
        if force { pendingForces += 1 }
        guard !queued else { return }
        queued = true
        pendingActivation = Task { @MainActor [weak self] in
            try await Task.sleep(for: .milliseconds(50))
            guard let self else { return }
            while let previous = self.inFlight {
                _ = await previous.task.result
                try Task.checkCancellation()
            }
            try Task.checkCancellation()
            self.queued = false
            try await self.activate(self.ownership, scheduled: true)
        }
    }

    private func replaceOwnership(_ next: NativeMenuBarAssessmentOwnership) async throws {
        try Task.checkCancellation()
        guard !suspended else { throw CancellationError() }
        supersedePendingActivation()
        try await activate(next, scheduled: false)
    }

    private func activate(_ next: NativeMenuBarAssessmentOwnership, scheduled: Bool) async throws {
        // Reserve the slot before waiting. A refresh queued during the wait
        // must observe the outcome of this direct request, not race it.
        let previous = inFlight
        let request = generation
        let task = Task { @MainActor in
            defer {
                if inFlight?.generation == request { inFlight = nil }
            }
            if let previous { _ = await previous.task.result }
            guard request == generation else { throw CancellationError() }
            let forces = pendingForces
            let allowed = proposedAllowList(for: next, force: forces > 0)
            // An ordinary scan can be queued before the previous call fails.
            // Compare the effective list here and leave its retry timer alone.
            if let retry, retry.generation == request, retry.forces == forces, retry.allowed == allowed,
               retry.task != nil || ContinuousClock.now < retry.deadline {
                throw retry.error
            }
            do {
                if next.hiddenBundles.isEmpty {
                    releaseAssertion()
                } else if forces > 0 || !isActive || allowed != allowedBundles {
                    try await applyAssertion(allowed: allowed, hiddenCount: next.hiddenBundles.count, generation: request)
                }
                if pendingForces == forces { pendingForces = 0 }
                let recovered = lastError != nil
                ownership = next
                if !committedHiddenBundles.isSubset(of: next.hiddenBundles) {
                    lastPartialReleaseUptime = ProcessInfo.processInfo.systemUptime
                }
                committedHiddenBundles = next.hiddenBundles
                retry?.task?.cancel()
                retry = nil
                retryAttempt = 0
                lastError = nil
                if recovered { didRecover?() }
            } catch {
                guard request == generation else { throw CancellationError() }
                lastError = error.localizedMessage
                Self.logger.error("assessment activationFailed=true scheduled=\(scheduled) retained=\(self.isActive) hiddenBundles=\(self.committedHiddenBundles.count)")
                if scheduled || hiddenBundles != committedHiddenBundles || forces > 0 {
                    scheduleRetry(allowed: allowed, forces: forces, error: error)
                }
                throw error
            }
        }
        inFlight = (request, task)
        try await task.value
    }

    // Never poll a healthy list. After the quick attempts, keep one slow
    // retry only while saved visibility is unfulfilled or the agent lost
    // its restriction. A rejected direct edit is not a new saved intent.
    private func scheduleRetry(allowed: Set<String>, forces: Int, error: Error) {
        guard !suspended, !hiddenBundles.isEmpty else { return }
        let slow = retryAttempt >= retryDelays.count
        let delay = slow ? recoveryDelay : retryDelays[retryAttempt]
        retry?.task?.cancel()
        retry = Retry(generation: generation, forces: forces, allowed: allowed, error: error,
                      slow: slow, deadline: .now + delay)
        // Inventory-only failures still throttle identical scans after the
        // quick attempts, without waking the process for a healthy restriction.
        guard !slow || needsRecovery else { return }
        if !slow { retryAttempt += 1 }
        retry?.task = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            guard !Task.isCancelled, let self else { return }
            self.retry = nil
            self.scheduleAssertion()
        }
    }

    private func proposedAllowList(for next: NativeMenuBarAssessmentOwnership, force: Bool) -> Set<String> {
        let hidden = next.hiddenBundles
        // A restored AX owner can be missing from both live inventories.
        // Carry it across this transition only, then use normal idle eviction.
        let observations = observedBundles.union(pendingObservations).union(next.revealedBundles)
            .union(committedHiddenBundles.subtracting(hidden))
        pendingObservations.removeAll()
        guard !hidden.isEmpty else { return [] }
        var allowed = Self.allowedBundleIdentifiers(ownBundle: Bundle.main.bundleIdentifier ?? "dev.hdh.MenuTidy",
            observedBundles: observations, runningBundles: runningBundles(), hiddenBundles: hidden)
        // Keep a small set of exited helpers to avoid reconnecting on every
        // relaunch. Discard the entire surplus on overflow or forced rebuild.
        // Live owners and this scan's observations are never capacity-limited.
        if !force, isActive {
            let idle = allowedBundles.subtracting(allowed).subtracting(hidden)
            if idle.count <= Self.idleBundleLimit { allowed.formUnion(idle) }
        }
        return allowed
    }

    private func applyAssertion(allowed: Set<String>, hiddenCount: Int, generation request: Int) async throws {
        let candidate = try makeAssertion(allowed: allowed)
        try await activateWithTimeout(candidate)
        guard request == generation else {
            candidate.invalidate()
            throw CancellationError()
        }
        let previous = assertion
        assertion = candidate
        allowedBundles = allowed
        previous?.invalidate()
        Self.logger.notice("assessment active=true allowedBundles=\(allowed.count) hiddenBundles=\(hiddenCount)")
    }

    private func makeAssertion(allowed: Set<String>) throws -> Assertion {
        #if DEBUG
        if let testAssertion { return try testAssertion(allowed) }
        #endif
        guard let assertionClass else {
            throw Failure(message: LocalizedMessage("无法创建 macOS 菜单栏原生显示断言。"))
        }
        let configuration = try makeConfiguration(allowed: allowed.sorted())
        let assertion = assertionClass.init()
        let selector = NSSelectorFromString(Self.activationSelector)
        typealias Activate = @convention(c) (AnyObject, Selector, AnyObject,
            @escaping @convention(block) (NSError?) -> Void) -> Void
        let activate = unsafeBitCast(assertion.method(for: selector), to: Activate.self)
        return Assertion(activate: { completion in
            activate(assertion, selector, configuration) { error in
                DispatchQueue.main.async { completion(error) }
            }
        }, invalidate: {
            assertion.perform(NSSelectorFromString(Self.invalidationSelector))
        }, invalidateLate: { [weak assertion] in
            // The native object can own its completion block. Keep only a
            // weak handle there, so a missing reply cannot create a cycle.
            assertion?.perform(NSSelectorFromString(Self.invalidationSelector))
        })
    }

    private func makeConfiguration(allowed: [String]) throws -> NSObject {
        guard let configurationClass else {
            throw Failure(message: LocalizedMessage("无法加载 macOS 菜单栏原生显示后端。"))
        }
        let configurationSelector = NSSelectorFromString(Self.configurationInitializer)
        // The private implementation indexes both arguments as NSArray. An
        // NSSet is accepted by Swift bridging but throws inside the framework.
        let systemItems = (0..<64).map { NSNumber(value: $0) } as NSArray
        let raw = (configurationClass as AnyObject).perform(NSSelectorFromString("alloc"))
            .map { $0.takeUnretainedValue() }
        guard let raw,
              let configuration = raw.perform(configurationSelector, with: systemItems,
                  with: allowed as NSArray)?.takeRetainedValue() as? NSObject else {
            throw Failure(message: LocalizedMessage("macOS 菜单栏原生显示后端拒绝了当前允许列表。"))
        }
        return configuration
    }

    @MainActor
    private final class ActivationState {
        var completed = false
        var discardLateSuccess: (() -> Void)?
    }

    private func activateWithTimeout(_ candidate: Assertion) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let state = ActivationState()
            let timeout = Task { @MainActor [activationTimeout] in
                do { try await Task.sleep(for: activationTimeout) } catch { return }
                guard !state.completed else { return }
                state.completed = true
                state.discardLateSuccess = candidate.invalidateLate
                candidate.invalidate()
                Self.logger.error("assessment activationTimedOut=true candidateInvalidated=true")
                continuation.resume(throwing: Failure(message: LocalizedMessage("macOS 菜单栏原生显示后端响应超时，选择已保留。")))
            }
            candidate.activate { [weak candidate] error in
                timeout.cancel()
                guard !state.completed else {
                    // A late success can re-establish a session that was
                    // invalidated while its XPC request was outstanding.
                    if error == nil, let discard = state.discardLateSuccess {
                        discard()
                        Self.logger.notice("assessment lateActivationDiscarded=true")
                    }
                    state.discardLateSuccess = nil
                    return
                }
                state.completed = true
                if let error {
                    candidate?.invalidate()
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            }
        }
    }

    private func releaseAssertion() {
        assertion?.invalidate()
        assertion = nil
        lastPartialReleaseUptime = nil
        committedHiddenBundles.removeAll()
        allowedBundles.removeAll()
    }

    private static func isApplicationBundle(_ bundle: String) -> Bool {
        guard !bundle.isEmpty, bundle != Bundle.main.bundleIdentifier,
              !bundle.lowercased().hasPrefix("com.apple.") else { return false }
        return bundle.utf8.count <= 255 && bundle.utf8.allSatisfy {
            (65...90).contains($0) || (97...122).contains($0) ||
                (48...57).contains($0) || $0 == 45 || $0 == 46 || $0 == 95
        }
    }
}
