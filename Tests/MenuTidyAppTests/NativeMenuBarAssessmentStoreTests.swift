import XCTest
@testable import MenuTidy

final class NativeMenuBarAssessmentStoreTests: XCTestCase {
    @MainActor
    func testOwnershipReconcileDropsBundlesRemovedFromPersistentIntent() {
        var state = NativeMenuBarAssessmentOwnership(
            ownedBundles: ["org.example.Clash", "org.example.Other"],
            hiddenBundles: ["org.example.Clash", "org.example.Other"],
            revealedBundles: ["org.example.Clash"])

        state.reconcile(desiredHiddenBundles: ["org.example.Other"])

        XCTAssertEqual(state.ownedBundles, ["org.example.Other"])
        XCTAssertEqual(state.hiddenBundles, ["org.example.Other"])
        XCTAssertTrue(state.revealedBundles.isEmpty)
    }

    @MainActor
    func testOwnershipReconcileWithNoPersistentIntentReleasesAllBundles() {
        var state = NativeMenuBarAssessmentOwnership(
            ownedBundles: ["org.example.Clash"],
            hiddenBundles: ["org.example.Clash"],
            revealedBundles: [])

        state.reconcile(desiredHiddenBundles: [])

        XCTAssertTrue(state.ownedBundles.isEmpty)
        XCTAssertTrue(state.hiddenBundles.isEmpty)
        XCTAssertTrue(state.revealedBundles.isEmpty)
    }

    @MainActor
    func testOwnershipReconcileKeepsTemporaryRevealForStillHiddenChoice() {
        var state = NativeMenuBarAssessmentOwnership(
            ownedBundles: ["org.example.Clash", "org.example.Other"],
            hiddenBundles: ["org.example.Clash", "org.example.Other"],
            revealedBundles: ["org.example.Clash"])

        state.reconcile(desiredHiddenBundles: ["org.example.Clash", "org.example.Other"])

        XCTAssertEqual(state.ownedBundles, ["org.example.Clash", "org.example.Other"])
        XCTAssertEqual(state.hiddenBundles, ["org.example.Other"])
        XCTAssertEqual(state.revealedBundles, ["org.example.Clash"])
    }

    @MainActor
    func testAssessmentAllowListRetainsMenuTidyAndSystemOwners() {
        let allowed = NativeMenuBarAssessmentStore.allowedBundleIdentifiers(
            ownBundle: "dev.hdh.MenuTidy",
            observedBundles: ["st", "com.apple.TextInputMenuAgent"],
            runningBundles: ["org.example.Visible", "st"],
            hiddenBundles: ["st"])

        XCTAssertFalse(allowed.contains("st"))
        XCTAssertTrue(allowed.contains("org.example.Visible"))
        XCTAssertTrue(allowed.contains("dev.hdh.MenuTidy"))
        XCTAssertTrue(allowed.contains("com.apple.MenuBarAgent"))
        XCTAssertTrue(allowed.contains("com.apple.controlcenter"))
        XCTAssertTrue(allowed.contains("com.apple.systemuiserver"))
        XCTAssertTrue(allowed.contains("com.apple.TextInputMenuAgent"))
    }

    @MainActor
    func testAssessmentAllowListDoesNotLetHiddenBundlesReenterThroughObservedInventory() {
        let allowed = NativeMenuBarAssessmentStore.allowedBundleIdentifiers(
            ownBundle: "dev.hdh.MenuTidy",
            observedBundles: ["st", "org.example.Helper"],
            runningBundles: [],
            hiddenBundles: ["st", "org.example.Helper"])

        XCTAssertEqual(allowed, [
            "com.apple.MenuBarAgent", "com.apple.controlcenter", "com.apple.systemuiserver",
            "dev.hdh.MenuTidy"
        ])
    }

    @MainActor
    func testReplacementAllowListKeepsOtherHiddenBundlesHiddenDuringTemporaryReveal() {
        let allowed = NativeMenuBarAssessmentStore.allowedBundleIdentifiers(
            ownBundle: "dev.hdh.MenuTidy",
            observedBundles: ["st", "org.example.OtherHidden"],
            runningBundles: [],
            hiddenBundles: ["org.example.OtherHidden"])

        XCTAssertTrue(allowed.contains("st"), "The clicked bundle must be the temporary visible target")
        XCTAssertFalse(allowed.contains("org.example.OtherHidden"),
            "Replacing the assertion must preserve every sibling hidden choice")
    }

    @MainActor
    func testStartupRecoveryTemporarilyReleasesPersistedHiddenBundles() {
        let persisted: Set<String> = ["org.example.BLEUnlock", "org.example.Other"]

        XCTAssertTrue(NativeMenuBarAssessmentStore.desiredHiddenBundles(
            persisted: persisted,
            recovering: [],
            startupRecoveryInProgress: true,
            assessmentReleased: true).isEmpty)
        XCTAssertEqual(NativeMenuBarAssessmentStore.desiredHiddenBundles(
            persisted: persisted,
            recovering: [],
            startupRecoveryInProgress: true,
            assessmentReleased: false), persisted)
        XCTAssertEqual(NativeMenuBarAssessmentStore.desiredHiddenBundles(
            persisted: persisted,
            recovering: ["org.example.Other"],
            startupRecoveryInProgress: false,
            assessmentReleased: true), ["org.example.BLEUnlock"])
    }

    @MainActor
    func testLaunchDiscoveryTemporarilyReleasesOnlyTheRelaunchingSavedBundle() {
        let persisted: Set<String> = ["org.example.BLEUnlock", "org.example.Other"]

        XCTAssertEqual(NativeMenuBarAssessmentStore.desiredHiddenBundles(
            persisted: persisted,
            recovering: ["org.example.BLEUnlock"],
            startupRecoveryInProgress: false,
            assessmentReleased: true), ["org.example.Other"])
    }

    @MainActor
    func testRefreshBurstUsesLatestInventoryAndSuppressesEquivalentReplacements() async throws {
        let backend = Backend()
        let store = backend.store()
        store.syncDesiredHiddenBundles([backend.a, backend.b])
        XCTAssertTrue(store.isAllowed(bundle: backend.a), "Intent is not a successful activation")
        for n in 0..<100 { store.refresh(observedBundles: ["org.example.Helper\(n)"]) }
        try await store.waitForPendingActivation()
        XCTAssertEqual(backend.requests.count, 1)
        XCTAssertTrue(store.allowedBundles.contains("org.example.Helper0"))
        XCTAssertTrue(store.allowedBundles.contains("org.example.Helper99"))
        XCTAssertFalse(store.isAllowed(bundle: backend.a))

        backend.running.remove(backend.other)
        for _ in 0..<50 { store.refresh(observedBundles: []) }
        try await store.waitForPendingActivation()
        XCTAssertEqual(backend.requests.count, 1, "Helper exits do not need a new session")
        store.refresh(observedBundles: [], force: true)
        store.refresh(observedBundles: [])
        try await store.waitForPendingActivation()
        XCTAssertEqual(backend.requests.count, 2)
        XCTAssertEqual(backend.events, ["activate 0", "activate 1", "invalidate 0"])
        store.restoreAll()
    }

    @MainActor
    func testLargeTransientInventoryShrinksWithoutDroppingLiveOrVisibleOwners() async throws {
        let backend = Backend()
        let store = backend.store()
        let active = Set((0..<160).map { "org.example.Active\($0)" })
        let transient = Set((0..<1000).map { "org.example.Transient\($0)" })
        backend.running.formUnion(active)
        store.syncDesiredHiddenBundles([backend.a])
        store.refresh(observedBundles: transient)
        try await store.waitForPendingActivation()
        XCTAssertTrue(store.allowedBundles.isSuperset(of: transient))
        store.refresh(observedBundles: ["org.example.AXOnly"])
        try await store.waitForPendingActivation()
        XCTAssertTrue(store.allowedBundles.isDisjoint(with: transient))
        XCTAssertTrue(store.allowedBundles.isSuperset(of: active))
        XCTAssertFalse(store.allowedBundles.contains(backend.a))
        for n in 0..<4 {
            store.admitArrivals(["org.example.Early\(n)", backend.a])
            try await store.waitForPendingActivation()
        }
        XCTAssertTrue(store.allowedBundles.contains("org.example.AXOnly"))
        XCTAssertTrue(store.allowedBundles.contains("org.example.Early0"))
        XCTAssertFalse(store.allowedBundles.contains(backend.a))
        store.refresh(observedBundles: [], force: true)
        try await store.waitForPendingActivation()
        XCTAssertTrue(store.allowedBundles.isSuperset(of: active))
        XCTAssertFalse(store.allowedBundles.contains("org.example.AXOnly"))
        XCTAssertFalse(store.allowedBundles.contains("org.example.Early0"))
        store.restoreAll()
    }

    @MainActor
    func testFailedRehideEventuallyRecoversWithoutScanOrRepeatedUserAction() async throws {
        let backend = Backend()
        let store = backend.store(retryDelays: Array(repeating: .milliseconds(10), count: 3),
                                  recoveryDelay: .milliseconds(150))
        try await backend.hideBoth(in: store)
        try await store.temporarilyReveal(bundle: backend.a)
        var recovered = 0
        store.didRecover = { recovered += 1 }
        backend.rejectionsRemaining = 4
        store.rehide(bundle: backend.a)
        try await backend.waitForRequestCount(6)
        XCTAssertTrue(store.isAllowed(bundle: backend.a))
        XCTAssertFalse(store.isAllowed(bundle: backend.b))
        XCTAssertEqual(recovered, 0)
        try await backend.waitForRequestCount(7)
        try await store.waitForPendingActivation()
        XCTAssertFalse(store.isAllowed(bundle: backend.a))
        XCTAssertFalse(store.isAllowed(bundle: backend.b))
        XCTAssertNil(store.lastError)
        XCTAssertEqual(recovered, 1)
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(backend.requests.count, 7, "No more polling once the missing restriction is restored")
        store.restoreAll()
    }

    @MainActor
    func testPositiveHitCanRepairSingleOrSiblingRehideAfterFastRetries() async throws {
        for single in [false, true] {
            let backend = Backend()
            let store = backend.store(retryDelays: [])
            store.syncDesiredHiddenBundles(single ? [backend.a] : [backend.a, backend.b])
            store.refresh(observedBundles: [])
            try await store.waitForPendingActivation()
            try await store.temporarilyReveal(bundle: backend.a)
            XCTAssertFalse(store.canRepairVisibility(bundle: backend.a, at: 100))
            backend.nextError = .rejected
            store.rehide(bundle: backend.a)
            do {
                try await store.waitForPendingActivation()
                XCTFail("A rejected activation must reach its waiter")
            } catch Backend.Failure.rejected {}
            XCTAssertEqual(store.isActive, !single)
            XCTAssertTrue(store.hasPendingHide(bundle: backend.a))
            XCTAssertTrue(store.canRepairVisibility(bundle: backend.a, at: 100))
            store.repairConfirmedVisibility(bundle: backend.a, at: 100)
            try await store.waitForPendingActivation()
            XCTAssertFalse(store.hasPendingHide(bundle: backend.a))
            XCTAssertFalse(store.isAllowed(bundle: backend.a))
            XCTAssertEqual(store.isAllowed(bundle: backend.b), single)
            XCTAssertFalse(store.canRepairVisibility(bundle: backend.a, at: 159))
            store.restoreAll()
        }
    }

    @MainActor
    func testPausedRecoveryResumesOnceAndNeverOverridesNewerVisibleChoice() async throws {
        let backend = Backend()
        let store = backend.store(retryDelays: [], recoveryDelay: .milliseconds(75))
        try await backend.hideBoth(in: store)
        try await store.temporarilyReveal(bundle: backend.a)
        backend.nextError = .rejected
        store.rehide(bundle: backend.a)
        _ = try? await store.waitForPendingActivation()
        store.setSuspended(true)
        store.refresh(observedBundles: [], force: true)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(backend.requests.count, 3)
        XCTAssertFalse(store.canRepairVisibility(bundle: backend.a, at: 100))
        store.setSuspended(false)
        try await store.waitForPendingActivation()
        XCTAssertEqual(backend.requests.count, 4)
        XCTAssertFalse(store.isAllowed(bundle: backend.a))
        try await store.temporarilyReveal(bundle: backend.a)
        backend.nextError = .rejected
        store.rehide(bundle: backend.a)
        _ = try? await store.waitForPendingActivation()
        let results = await store.changeVisibility([backend.a: false], observedBundles: [])
        try XCTUnwrap(results[backend.a]).get()
        let count = backend.requests.count
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(backend.requests.count, count)
        XCTAssertFalse(store.isManaged(bundle: backend.a))
        XCTAssertTrue(store.isAllowed(bundle: backend.a))
        XCTAssertFalse(store.isAllowed(bundle: backend.b))
        store.restoreAll()
    }

    @MainActor
    func testPositiveVisibilityRepairRejectsRevealsAndIsRateLimitedAcrossApplications() async throws {
        let backend = Backend()
        let store = backend.store()
        try await backend.hideBoth(in: store)
        store.repairConfirmedVisibility(bundle: backend.other, at: 100)
        try await store.waitForPendingActivation()
        XCTAssertEqual(backend.requests.count, 1)
        store.repairConfirmedVisibility(bundle: backend.a, at: 100)
        try await store.waitForPendingActivation()
        XCTAssertEqual(backend.requests.count, 2)
        store.repairConfirmedVisibility(bundle: backend.b, at: 120)
        try await store.waitForPendingActivation()
        XCTAssertEqual(backend.requests.count, 2)
        try await store.temporarilyReveal(bundle: backend.a)
        XCTAssertFalse(store.canRepairVisibility(bundle: backend.a, at: 161))
        XCTAssertFalse(store.canRepairVisibility(bundle: backend.b, at: 161))
        store.rehide(bundle: backend.a)
        try await store.waitForPendingActivation()
        XCTAssertTrue(store.canRepairVisibility(bundle: backend.b, at: 161))
        store.restoreAll()
        XCTAssertFalse(store.canRepairVisibility(bundle: backend.b, at: 161))
    }

    @MainActor
    func testFailedDirectChangeKeepsCommittedStateAndRejectsLateCallback() async throws {
        let backend = Backend()
        let store = backend.store(timeout: .milliseconds(80))
        try await backend.hideBoth(in: store)
        let previous = store.allowedBundles
        backend.automatic = false
        let results = await store.changeVisibility([backend.b: false], observedBundles: [])
        let result = try XCTUnwrap(results[backend.b])
        XCTAssertThrowsError(try result.get())
        XCTAssertNotNil(store.lastError)
        XCTAssertEqual(store.managedBundles, [backend.a, backend.b])
        XCTAssertEqual(store.allowedBundles, previous)
        XCTAssertEqual(backend.events, ["activate 0", "activate 1", "invalidate 1"])
        XCTAssertNil(backend.latestAssertion, "Late cleanup must not retain an abandoned candidate or configuration")

        backend.automatic = true
        try await store.temporarilyReveal(bundle: backend.a)
        backend.finish(1)
        XCTAssertEqual(store.revealedBundles, [backend.a])
        XCTAssertTrue(store.isAllowed(bundle: backend.a))
        XCTAssertFalse(store.isAllowed(bundle: backend.b))
        XCTAssertEqual(backend.events.suffix(3), ["activate 2", "invalidate 0", "invalidate 1"])
        XCTAssertNil(store.lastError)
        store.restoreAll()
    }

    @MainActor
    func testScheduledRehideFailureIsReportedAndRetriedWithoutAnotherScan() async throws {
        let backend = Backend()
        let store = backend.store()
        try await backend.hideBoth(in: store)
        try await store.temporarilyReveal(bundle: backend.a)
        store.syncDesiredHiddenBundles([backend.a, backend.b])
        XCTAssertEqual(store.revealedBundles, [backend.a])
        backend.nextError = .rejected
        store.rehide(bundle: backend.a)
        do {
            try await store.waitForPendingActivation()
            XCTFail("A failed re-hide must reach its caller")
        } catch Backend.Failure.rejected {}
        XCTAssertTrue(store.isAllowed(bundle: backend.a))
        XCTAssertFalse(store.isAllowed(bundle: backend.b))
        XCTAssertEqual(store.hiddenBundles, [backend.a, backend.b])
        XCTAssertFalse(backend.events.contains("invalidate 1"))
        try await backend.waitForRequestCount(4)
        try await store.waitForPendingActivation()
        XCTAssertFalse(store.isAllowed(bundle: backend.a))
        XCTAssertFalse(store.isAllowed(bundle: backend.b))
        XCTAssertNil(store.lastError)
        XCTAssertEqual(backend.events.suffix(2), ["activate 3", "invalidate 1"])
        store.restoreAll()
    }

    @MainActor
    func testConcurrentWaitersSeeTheSameFailureAndARefreshRetriesTheLostRestriction() async throws {
        let backend = Backend()
        let store = backend.store()
        try await backend.hideBoth(in: store)
        backend.automatic = false
        store.refresh(observedBundles: [], force: true)
        let first = Task { try await store.waitForPendingActivation() }
        let second = Task { try await store.waitForPendingActivation() }
        try await backend.waitForRequestCount(2)
        backend.nextError = .rejected
        backend.finish(1)
        for waiter in [first, second] {
            do {
                try await waiter.value
                XCTFail("All waiters on a rejected activation must fail")
            } catch Backend.Failure.rejected {}
        }
        backend.automatic = true
        store.refresh(observedBundles: [])
        try await store.waitForPendingActivation()
        XCTAssertEqual(backend.requests.count, 3, "A failed forced update is still needed")
        XCTAssertNil(store.lastError)
        store.restoreAll()
    }

    @MainActor
    func testSingleHiddenBundleCanRevealRehideAndBecomePermanentlyVisible() async throws {
        let backend = Backend()
        let store = backend.store()
        store.syncDesiredHiddenBundles([backend.a])
        store.refresh(observedBundles: [])
        try await store.waitForPendingActivation()
        try await store.temporarilyReveal(bundle: backend.a)
        XCTAssertFalse(store.isActive)
        XCTAssertEqual(store.managedBundles, [backend.a])
        store.syncDesiredHiddenBundles([backend.a])
        store.rehide(bundle: backend.a)
        try await store.waitForPendingActivation()
        XCTAssertFalse(store.isAllowed(bundle: backend.a))
        let results = await store.changeVisibility([backend.a: false], observedBundles: [])
        try XCTUnwrap(results[backend.a]).get()
        XCTAssertFalse(store.isActive)
        XCTAssertTrue(store.managedBundles.isEmpty)
        XCTAssertEqual(backend.events, ["activate 0", "invalidate 0", "activate 1", "invalidate 1"])
    }

    @MainActor
    func testPendingRefreshThenDirectRevealNeverOverlapsPrivateCalls() async throws {
        let backend = Backend()
        let store = backend.store()
        try await backend.hideBoth(in: store)
        backend.automatic = false
        store.refresh(observedBundles: ["org.example.New"])
        try await backend.waitForRequestCount(2)
        let reveal = Task { try await store.temporarilyReveal(bundle: backend.a) }
        try await Task.sleep(for: .milliseconds(80))
        for _ in 0..<50 { store.refresh(observedBundles: []) }
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(backend.requests.count, 2)
        XCTAssertFalse(backend.events.contains("invalidate 0"))
        backend.finish(1)
        try await backend.waitForRequestCount(3)
        backend.automatic = true
        backend.finish(2)
        try await reveal.value
        try await store.waitForPendingActivation()
        XCTAssertEqual(backend.events, ["activate 0", "activate 1", "invalidate 1", "activate 2", "invalidate 0"])
        XCTAssertEqual(backend.maxPending, 1)
        XCTAssertEqual(store.revealedBundles, [backend.a])
        XCTAssertFalse(store.isAllowed(bundle: backend.b))
        store.restoreAll()
    }

    @MainActor
    func testSupersededRevealCannotOverwriteNewerHiddenIntent() async throws {
        let backend = Backend()
        let store = backend.store()
        try await backend.hideBoth(in: store)
        backend.automatic = false
        let reveal = Task { try await store.temporarilyReveal(bundle: backend.a) }
        try await backend.waitForRequestCount(2)
        store.syncDesiredHiddenBundles([backend.a, backend.other])
        store.refresh(observedBundles: [])
        backend.automatic = true
        backend.finish(1)
        do {
            try await reveal.value
            XCTFail("A superseded reveal cannot report success")
        } catch is CancellationError {}
        try await store.waitForPendingActivation()
        XCTAssertEqual(store.hiddenBundles, [backend.a, backend.other])
        XCTAssertEqual(store.managedBundles, [backend.a, backend.other])
        XCTAssertTrue(store.revealedBundles.isEmpty)
        XCTAssertEqual(backend.events, ["activate 0", "activate 1", "invalidate 1", "activate 2", "invalidate 0"])
        store.restoreAll()
    }

    @MainActor
    func testRestoreAllCancelsQueuedWorkAndDiscardsAlreadyStartedActivation() async throws {
        let backend = Backend()
        let store = backend.store()
        try await backend.hideBoth(in: store)
        backend.automatic = false
        store.refresh(observedBundles: [], force: true)
        try await backend.waitForRequestCount(2)
        store.refresh(observedBundles: ["org.example.New"])
        store.restoreAll()
        backend.finish(1)
        try await Task.sleep(for: .milliseconds(100))
        try await store.waitForPendingActivation()
        XCTAssertFalse(store.isActive)
        XCTAssertTrue(store.managedBundles.isEmpty)
        XCTAssertTrue(store.allowedBundles.isEmpty)
        XCTAssertEqual(backend.events, ["activate 0", "activate 1", "invalidate 0", "invalidate 1"])
    }

    @MainActor
    private final class Backend {
        typealias Store = NativeMenuBarAssessmentStore
        enum Failure: Error { case rejected, missingRequest }

        let a = "org.example.A"
        let b = "org.example.B"
        let other = "org.example.Visible"
        lazy var running: Set<String> = [a, b, other]
        var requests: [Set<String>] = []
        var events: [String] = []
        var automatic = true
        var nextError: Failure?
        var rejectionsRemaining = 0
        weak var latestAssertion: Store.Assertion?
        var maxPending = 0
        private var callbacks: [Int: Store.Assertion.Completion] = [:]

        func store(timeout: Duration = .seconds(3), retryDelays: [Duration]? = nil,
                   recoveryDelay: Duration = .seconds(60)) -> Store {
            Store(runningBundles: { self.running }, timeout: timeout,
                  retryDelays: retryDelays, recoveryDelay: recoveryDelay) { allowed in
                let id = self.requests.count
                self.requests.append(allowed)
                let assertion = Store.Assertion(activate: { completion in
                    self.events.append("activate \(id)")
                    self.callbacks[id] = completion
                    self.maxPending = max(self.maxPending, self.callbacks.count)
                    if self.automatic { self.finish(id) }
                }, invalidate: {
                    self.events.append("invalidate \(id)")
                })
                self.latestAssertion = assertion
                return assertion
            }
        }

        func hideBoth(in store: Store) async throws {
            let results = await store.changeVisibility([a: true, b: true], observedBundles: running)
            try XCTUnwrap(results[a]).get()
            try XCTUnwrap(results[b]).get()
            XCTAssertEqual(store.hiddenBundles, [a, b])
        }

        func finish(_ id: Int) {
            guard let callback = callbacks.removeValue(forKey: id) else {
                XCTFail("Unexpected completion \(id)")
                return
            }
            let error: Failure? = rejectionsRemaining > 0 ? .rejected : nextError
            if rejectionsRemaining > 0 { rejectionsRemaining -= 1 }
            nextError = nil
            callback(error)
        }

        func waitForRequestCount(_ count: Int) async throws {
            let deadline = ContinuousClock.now + .seconds(2)
            while requests.count < count {
                guard ContinuousClock.now < deadline else { throw Failure.missingRequest }
                try await Task.sleep(for: .milliseconds(5))
            }
        }
    }
}
