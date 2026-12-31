import Foundation
import MenuTidyCore
import XCTest
@testable import MenuTidy

/// Exercise the model after a real source identity was handed off without
/// usable geometry. The initial model has only the saved application choice.
@MainActor
final class StartupConcealedInventoryTests: XCTestCase {
    func testStartupObservationSurvivesEmptyScansAndRecoveryWithoutRelease() async throws {
        let f = try Fixture()
        defer { f.dispose() }
        try await f.publishStartupObservation()
        try await f.assertSurvivesEmptyScans()
    }

    func testOrdinarySourceSeenBeforeConfirmationSurvivesSubsequentConcealment() async throws {
        let f = try Fixture()
        defer { f.dispose() }
        XCTAssertTrue(f.model.panelItems.isEmpty)
        f.installSource(f.earlyID, reliable: false)
        await f.scan(at: 101)
        try f.assertOnlySource(f.earlyID)
        XCTAssertTrue(try XCTUnwrap(f.model.panelItems.first).isPending)
        f.confirmHide()
        try await f.assertSurvivesEmptyScans()
    }

    func testOrdinarySourceLostWithoutHideConfirmationIsNotRetained() async throws {
        let f = try Fixture()
        defer { f.dispose() }
        f.installSource(f.earlyID, reliable: false)
        await f.scan(at: 101)
        try f.assertOnlySource(f.earlyID)
        f.system.snapshots = []
        await f.scan(at: 102)
        XCTAssertTrue(f.model.panelItems.isEmpty)
        XCTAssertFalse(f.model.items.contains { $0.id == f.earlyID })
        try f.assertSavedChoice()
    }

    func testTrayClickUsesConfirmedStartupObservationBeforeFirstRecovery() async throws {
        let f = try Fixture()
        defer { f.dispose() }
        try await f.publishStartupObservation()
        let id = try XCTUnwrap(f.model.panelItems.first).id
        var revealedAtScan: [Bool] = []
        f.system.beforeScan = {
            let revealed = f.system.revealedBundles.contains(f.bundle)
            revealedAtScan.append(revealed)
            // Until the user actually opens this icon, AX has no source.
            if revealed { f.installSource(id, reliable: true) }
            else { XCTAssertTrue(f.system.snapshots.isEmpty) }
        }
        f.system.beforePanelPress = {
            XCTAssertEqual(f.system.revealedBundles, [f.bundle])
            XCTAssertEqual(f.system.allowed[f.bundle], true)
            let source = try XCTUnwrap(f.system.snapshots.first)
            XCTAssertEqual(source.id, id)
            XCTAssertTrue(source.hasReliableGeometry)
            XCTAssertFalse(source.startupObservation)
        }
        f.model.showIconPanelFromControl()
        f.model.activatePanelItem(id: id)
        await f.model.waitForTestingOperations()

        XCTAssertEqual(revealedAtScan, [false, true])
        XCTAssertEqual(f.system.panelPressCount, 1)
        XCTAssertEqual(f.system.panelStatusReadCount, 1)
        XCTAssertNil(f.model.panelError)
        XCTAssertNil(f.model.panelActivationError)
        XCTAssertNil(f.model.positionRecoveryMessage)
        XCTAssertEqual(f.system.rehiddenBundles, [f.bundle])
        XCTAssertTrue(f.system.revealedBundles.isEmpty)
        XCTAssertTrue(f.system.restoredBundles.isEmpty)
        XCTAssertEqual(f.system.allowed[f.bundle], false)
        XCTAssertNil(f.defaults.string(forKey: "nativeStartupEnvironment.v1"))
        try f.assertOnlySource(id)
        try f.assertSavedChoice()
    }

    func testSiblingArrivingBetweenPanelDisplayAndFirstClickPreventsDispatch() async throws {
        let f = try Fixture()
        defer { f.dispose() }
        try await f.publishStartupObservation()
        f.model.showIconPanelFromControl()
        let id = try XCTUnwrap(f.model.panelItems.first).id
        f.addSibling()
        f.model.activatePanelItem(id: id)
        await f.model.waitForTestingOperations()

        XCTAssertNotNil(f.model.panelActivationError)
        XCTAssertTrue(f.model.panelItems.isEmpty)
        XCTAssertEqual(f.system.panelPressCount, 0)
        XCTAssertTrue(f.system.revealedBundles.isEmpty)
        XCTAssertTrue(f.system.rehiddenBundles.isEmpty)
        XCTAssertTrue(f.system.restoredBundles.isEmpty)
        XCTAssertEqual(f.system.allowed[f.bundle], false)
        try f.assertSavedChoice()
    }

    func testSiblingJoiningWithoutANewIconInvalidatesStartupObservationOnPartialAndFullScans() async throws {
        for partial in [true, false] {
            let f = try Fixture()
            defer { f.dispose() }
            try await f.publishStartupObservation()
            try await f.scanWhileConcealed()
            let sibling = f.addSibling()
            if partial { f.system.enumerationOwners = [sibling] }
            await f.scan(at: 104)
            XCTAssertFalse(f.model.items.contains { $0.id == f.earlyID })
            XCTAssertTrue(f.model.panelItems.isEmpty)
            let waiting = try XCTUnwrap(f.model.items.first { $0.bundleIdentifier == f.bundle && $0.isAwaitingDiscovery })
            XCTAssertFalse(f.model.trayDiscoveryConnectionFailed(id: waiting.id))
            f.system.enumerationOwners = nil
            try await f.recover()
            XCTAssertEqual(f.hiddenDuringRecovery, [false])
            XCTAssertTrue(f.model.desiredNativeAssessmentBundles.isEmpty)
            XCTAssertTrue(f.model.panelItems.isEmpty)
            XCTAssertEqual(f.system.panelPressCount, 0)
            XCTAssertNotNil(f.system.maintenanceTimer)
            try f.assertSavedChoice()
        }
    }

    func testDenialOwnerReplacementOrLostConfirmationInvalidatesConcealedSource() async throws {
        enum Change: CaseIterable { case denied, reusedPID, newPID, noLongerHidden }
        for change in Change.allCases {
            let f = try Fixture()
            defer { f.dispose() }
            try await f.publishStartupObservation()
            try await f.scanWhileConcealed()
            switch change {
            case .denied:
                // An explicit failure must also invalidate an otherwise
                // retained source on a partial enumeration.
                f.system.enumerationOwners = []
                let owner = MenuBarOwner(pid: f.pid, bundleIdentifier: f.bundle, name: "Fixture", launchTime: 90)
                f.system.ownerReadFailures = [.init(owner: owner, error: MenuBarClientRecoveryPolicy.apiDisabledError)]
            case .reusedPID, .newPID:
                f.system.identities[f.earlyID] = .init(id: f.earlyID, pid: change == .newPID ? f.pid + 1 : f.pid,
                    bundleIdentifier: f.bundle, launchTime: 103)
            case .noLongerHidden:
                f.system.allowed[f.bundle] = true
            }
            await f.scan(at: 104)
            XCTAssertFalse(f.model.items.contains { $0.id == f.earlyID }, "\(change)")
            XCTAssertTrue(f.model.panelItems.isEmpty, "\(change)")
            let waiting = try XCTUnwrap(f.model.items.first { $0.bundleIdentifier == f.bundle && $0.isAwaitingDiscovery })
            XCTAssertEqual(f.model.trayDiscoveryConnectionFailed(id: waiting.id), change == .denied, "\(change)")

            f.system.enumerationOwners = nil
            try await f.recover()
            XCTAssertEqual(f.hiddenDuringRecovery, [false], "\(change)")
            XCTAssertTrue(f.model.desiredNativeAssessmentBundles.isEmpty, "\(change)")
            XCTAssertNotNil(f.system.maintenanceTimer, "\(change)")
            XCTAssertTrue(f.model.panelItems.isEmpty, "\(change)")
            try f.assertSavedChoice()
        }
    }

    func testFreshNodeDuringRecoveryReplacesConcealedSourceForSubsequentScans() async throws {
        let f = try Fixture()
        defer { f.dispose() }
        try await f.publishStartupObservation()
        try await f.scanWhileConcealed()
        f.replaceDuringRecovery = true
        try await f.recover()

        f.assertUninterruptedHide()
        try f.assertOnlySource(f.freshID)
        f.system.snapshots = []
        await f.scan(at: 113)
        try f.assertOnlySource(f.freshID)
        try f.assertSavedChoice()
    }

    func testDisplayChangeKeepsConfirmedStartupOwnerHiddenAndReassertsAfterScan() async throws {
        let f = try Fixture()
        defer { f.dispose() }
        try await f.completeStartup()
        f.observeRefreshes()
        f.system.uptime = 120
        f.model.screenLayoutDidChange()
        try await f.fire(at: 122)

        XCTAssertEqual(f.refreshTimes, [122])
        XCTAssertEqual(f.hiddenAtRefresh, [[f.bundle]])
        XCTAssertEqual(f.system.displayAssessmentRefreshes, 1)
        f.assertUninterruptedHide()
        try f.assertOnlySource(f.earlyID)
        XCTAssertFalse(try XCTUnwrap(f.model.panelItems.first).isPending)
        try await f.fire(at: 125.99)
        XCTAssertEqual(f.system.displayAssessmentRefreshes, 1)
        // The delayed reassertions must still run, without rescanning AX or
        // leaving a periodic wake-up after the last one.
        for (index, time) in [126.0, 130, 138, 154].enumerated() {
            try await f.fire(at: time)
            XCTAssertEqual(f.system.displayAssessmentRefreshes, index + 2)
            f.assertUninterruptedHide()
        }
        XCTAssertEqual(f.refreshTimes, [122])
        XCTAssertNil(f.system.maintenanceTimer)
        try f.assertSavedChoice()
    }

    private func completeStartupWithPeer(_ f: Fixture) async throws -> Set<String> {
        let both: Set<String> = [f.bundle, f.peer]
        f.model.noteRunningApplications([f.owner, f.peerOwner])
        f.system.managedBundles = both
        for bundle in both { f.system.allowed[bundle] = false }
        f.installSource(f.earlyID, reliable: false, startupObservation: true)
        f.system.identities[f.peer] = .init(id: f.peer, pid: f.peerOwner.pid,
            bundleIdentifier: f.peer, launchTime: f.peerOwner.launchTime)
        f.system.snapshots.append(MenuBarItemSnapshot(id: f.peer, processIdentifier: f.peerOwner.pid,
            name: "Peer", ownerName: "Peer", bundleIdentifier: f.peer, frame: .zero,
            hasReliableGeometry: false, canMove: true, detail: "", persistentIdentity: false,
            ownIdentifier: nil, startupObservation: true))
        await f.scan(at: 101)
        f.system.snapshots = []
        try await f.recover()
        XCTAssertEqual(Set(f.model.panelItems.compactMap(\.bundleIdentifier)), both)
        XCTAssertFalse(f.model.panelItems.contains(where: \.isPending))
        XCTAssertNil(f.system.maintenanceTimer)
        return both
    }

    func testDisplayScanDenialReleasesOnlyAffectedOwnerUntilItsSourceReturns() async throws {
        let f = try Fixture(includePeer: true)
        defer { f.dispose() }
        let both = try await completeStartupWithPeer(f)
        f.observeRefreshes()
        f.system.uptime = 120
        f.model.screenLayoutDidChange()
        f.system.ownerReadFailures = [.init(owner: f.owner, error: MenuBarClientRecoveryPolicy.apiDisabledError)]
        try await f.fire(at: 122)
        XCTAssertEqual(f.hiddenAtRefresh, [both])
        XCTAssertEqual(f.system.displayAssessmentReleases, 0)
        XCTAssertEqual(f.system.restoredBundles, [f.bundle])
        XCTAssertEqual(f.system.allowed[f.bundle], true)
        XCTAssertEqual(f.system.allowed[f.peer], false)
        XCTAssertEqual(f.model.desiredNativeAssessmentBundles, [f.peer])
        XCTAssertEqual(f.model.panelItems.map(\.id), [f.peer])
        let denied = try XCTUnwrap(f.model.items.first { $0.bundleIdentifier == f.bundle })
        XCTAssertTrue(f.model.trayDiscoveryConnectionFailed(id: denied.id))

        f.system.ownerReadFailures = []
        let peerIdentity = try XCTUnwrap(f.system.identities[f.peer])
        f.installSource(f.freshID, reliable: true)
        f.system.identities[f.peer] = peerIdentity
        try await f.fire(at: 124)
        XCTAssertEqual(f.hiddenAtRefresh, [both, [f.peer]])
        XCTAssertEqual(f.system.displayAssessmentReleases, 0)
        XCTAssertEqual(f.system.restoredBundles, [f.bundle])
        XCTAssertEqual(f.system.managedBundles, both)
        XCTAssertEqual(f.system.allowed[f.bundle], false)
        XCTAssertEqual(f.system.allowed[f.peer], false)
        XCTAssertEqual(f.model.desiredNativeAssessmentBundles, both)
        XCTAssertEqual(Set(f.model.panelItems.map(\.id)), [f.peer, f.freshID])
        XCTAssertFalse(f.model.trayDiscoveryConnectionFailed(id: f.freshID))
        XCTAssertFalse(f.model.panelItems.contains(where: \.isPending))
    }

    func testTwoUnlocksRefreshOnceEachWithoutRestartingCompletedStartup() async throws {
        let f = try Fixture()
        defer { f.dispose() }
        try await f.completeStartup()
        f.observeRefreshes()
        let batches = f.system.visibilityBatches.count
        for (index, unlock) in [120.0, 150].enumerated() {
            f.system.uptime = unlock - 1
            f.model.setDesktopSessionAvailableForTesting(false)
            XCTAssertNil(f.system.maintenanceTimer)
            f.system.uptime = unlock
            f.model.setDesktopSessionAvailableForTesting(true)
            try await f.fire(at: unlock + 2)
            XCTAssertEqual(f.refreshTimes.count, index + 1)
            XCTAssertEqual(f.refreshTimes.last, unlock + 2)
            XCTAssertEqual(f.hiddenAtRefresh.last, [f.bundle])
            XCTAssertEqual(f.system.visibilityBatches.count, batches)
            XCTAssertNil(f.system.maintenanceTimer, "A completed process must not arm another ten-second scan")
            f.assertUninterruptedHide()
            try f.assertOnlySource(f.earlyID)
        }
        try f.assertSavedChoice()
    }

    func testUnlockBeforeInitialRecoveryDoesNotConsumeTheStartupAttempt() async throws {
        let f = try Fixture()
        defer { f.dispose() }
        f.model.noteRunningApplications([f.owner])
        try await f.publishStartupObservation()
        f.system.uptime = 103
        f.model.setDesktopSessionAvailableForTesting(false)
        f.system.uptime = 104
        f.model.setDesktopSessionAvailableForTesting(true)
        try await f.fire(at: 106)
        XCTAssertNil(f.defaults.string(forKey: "nativeStartupEnvironment.v1"))
        XCTAssertNotNil(f.system.maintenanceTimer)
        try await f.recover()
        f.assertUninterruptedHide()
        try f.assertOnlySource(f.earlyID)
        XCTAssertNil(f.system.maintenanceTimer)
    }

    func testProcessStartedLockedStillPerformsFirstRecoveryAfterUnlock() async throws {
        let f = try Fixture(startLocked: true)
        defer { f.dispose() }
        f.model.noteRunningApplications([f.owner])
        f.confirmHide()
        f.installSource(f.earlyID, reliable: false)
        f.observeRefreshes()
        XCTAssertNil(f.system.maintenanceTimer)
        f.system.uptime = 120
        f.model.setDesktopSessionAvailableForTesting(true)
        try await f.fire(at: 122)
        XCTAssertEqual(f.refreshTimes, [122])
        XCTAssertNil(f.defaults.string(forKey: "nativeStartupEnvironment.v1"))
        XCTAssertNotNil(f.system.maintenanceTimer)
        f.system.snapshots = []
        try await f.fire(at: 132)
        XCTAssertEqual(f.refreshTimes, [122, 132])
        XCTAssertNotNil(f.defaults.string(forKey: "nativeStartupEnvironment.v1"))
        try f.assertOnlySource(f.earlyID)
        XCTAssertNil(f.system.maintenanceTimer)
    }

    func testPIDReusedWhileLockedStillRequiresRecoveryForReplacementOwner() async throws {
        let f = try Fixture()
        defer { f.dispose() }
        try await f.completeStartup()
        f.observeRefreshes()
        f.system.uptime = 119
        f.model.setDesktopSessionAvailableForTesting(false)
        let replacement = MenuBarOwner(pid: f.pid, bundleIdentifier: f.bundle, name: "Replacement", launchTime: 120)
        f.system.uptime = 120
        f.system.identities = [f.freshID: .init(id: f.freshID, pid: f.pid,
            bundleIdentifier: f.bundle, launchTime: replacement.launchTime)]
        f.model.noteRunningApplications([replacement])
        f.model.setDesktopSessionAvailableForTesting(true)
        try await f.fire(at: 122)
        XCTAssertEqual(f.refreshTimes, [122])
        XCTAssertTrue(f.model.panelItems.isEmpty)
        XCTAssertFalse(f.model.items.contains { $0.id == f.earlyID })
        XCTAssertNotNil(f.system.maintenanceTimer)
        f.installSource(f.freshID, reliable: true, epoch: replacement.launchTime)
        try await f.fire(at: 132)
        XCTAssertEqual(f.refreshTimes, [122, 132])
        try f.assertOnlySource(f.freshID)
        XCTAssertEqual(f.system.allowed[f.bundle], false)
        XCTAssertEqual(f.model.trayPlacementOutstandingCount, 0)
        try f.assertSavedChoice()
    }

    func testSecondLayoutChangeDuringFirstPostUnlockDisplayScanCannotStrandStartup() async throws {
        let f = try Fixture()
        defer { f.dispose() }
        try await f.completeStartup()
        f.observeRefreshes()
        f.system.uptime = 118
        f.model.screenLayoutDidChange()
        XCTAssertNotNil(f.system.maintenanceTimer)
        f.system.uptime = 118.25
        f.model.setDesktopSessionAvailableForTesting(false)
        XCTAssertNil(f.system.maintenanceTimer)

        // The process changed during the lock. Resume must request a cold
        // recovery while the earlier display change is still outstanding.
        f.system.uptime = 120
        let replacement = MenuBarOwner(pid: f.pid, bundleIdentifier: f.bundle, name: "Replacement", launchTime: 120)
        f.system.identities = [f.freshID: .init(id: f.freshID, pid: replacement.pid,
            bundleIdentifier: f.bundle, launchTime: replacement.launchTime)]
        f.model.noteRunningApplications([replacement])
        f.model.setDesktopSessionAvailableForTesting(true)
        try await f.fire(at: 122)
        XCTAssertEqual(f.refreshTimes, [122])
        XCTAssertTrue(f.model.panelItems.isEmpty)
        XCTAssertEqual(f.system.displayAssessmentReleases, 0)

        // Change the layout *inside* the next read. Its generation is now
        // obsolete and cannot complete the pending display recovery.
        var invalidated = false
        f.system.beforeScan = {
            guard f.model.isRefreshing else { return }
            f.refreshTimes.append(f.system.uptime)
            guard !invalidated else { return }
            XCTAssertEqual(f.system.displayAssessmentReleases, 1)
            invalidated = true
            f.model.screenLayoutDidChange()
        }
        try await f.fire(at: 123)
        XCTAssertTrue(invalidated)
        XCTAssertEqual(f.refreshTimes, [122, 123])
        XCTAssertNotNil(f.system.maintenanceTimer, "The superseded display read must leave a runnable recovery")
        f.installSource(f.freshID, reliable: true, epoch: replacement.launchTime)
        var reassertedAfterRecovery = false
        for time in stride(from: 125.0, through: 187.0, by: 2.0) {
            guard f.system.maintenanceTimer != nil else { break }
            let wasHidden = f.system.managedBundles.contains(f.bundle) && f.system.allowed[f.bundle] == false
            let previousRefreshes = f.system.displayAssessmentRefreshes
            let previousReads = f.refreshTimes.count
            try await f.fire(at: time)
            if wasHidden, f.refreshTimes.count == previousReads,
               f.system.displayAssessmentRefreshes > previousRefreshes {
                reassertedAfterRecovery = true
            }
        }
        XCTAssertTrue((4...5).contains(f.refreshTimes.count), "Unexpected full scans: \(f.refreshTimes)")
        XCTAssertTrue(reassertedAfterRecovery)
        XCTAssertLessThanOrEqual(f.system.displayAssessmentRefreshes, 5)
        XCTAssertEqual(f.system.displayAssessmentReleases, 1)
        XCTAssertEqual(f.system.managedBundles, [f.bundle])
        XCTAssertEqual(f.system.allowed[f.bundle], false)
        XCTAssertEqual(f.model.desiredNativeAssessmentBundles, [f.bundle])
        try f.assertOnlySource(f.freshID)
        XCTAssertFalse(try XCTUnwrap(f.model.panelItems.first).isPending)
        XCTAssertEqual(f.model.trayPlacementOutstandingCount, 0)
        XCTAssertNil(f.model.positionRecoveryMessage)
        XCTAssertNil(f.system.maintenanceTimer)
        try f.assertSavedChoice()
    }

    func testTemporaryHelperExitRecoversOriginalHiddenSourceWithoutANewAXRoot() async throws {
        let f = try Fixture()
        defer { f.dispose() }
        try await f.completeStartup()
        f.observeRefreshes()
        let helper = f.addSibling(at: 120)
        f.model.noteRunningApplications([f.owner, helper])
        XCTAssertTrue(f.system.snapshots.isEmpty)
        await f.scan(at: 121)
        XCTAssertTrue(f.model.panelItems.isEmpty, "An ambiguous startup owner cannot be clicked")
        XCTAssertEqual(f.system.allowed[f.bundle], false)

        f.system.uptime = 122
        f.system.identities.removeValue(forKey: "session:helper")
        f.model.noteRunningApplications([f.owner])
        XCTAssertTrue(f.system.snapshots.isEmpty)
        // The surviving owner must come back through existing maintenance,
        // without a manual refresh or a minute-long passive wait.
        try await f.fire(at: 123)
        XCTAssertEqual(f.hiddenAtRefresh, [[f.bundle], [f.bundle]])
        f.assertUninterruptedHide()
        try f.assertOnlySource(f.earlyID)
        XCTAssertFalse(try XCTUnwrap(f.model.panelItems.first).isPending)
        XCTAssertEqual(f.system.panelPressCount, 0)
        XCTAssertNil(f.system.maintenanceTimer)
        try f.assertSavedChoice()
    }

    func testEmptyScanDuringTemporaryRevealRestoresTheRowOnlyAfterRehiding() async throws {
        let f = try Fixture()
        defer { f.dispose() }
        try await f.completeStartup()
        f.system.allowed[f.bundle] = true
        f.system.revealedBundles.insert(f.bundle)
        await f.scan(at: 120)
        XCTAssertTrue(f.model.panelItems.isEmpty)
        XCTAssertFalse(f.model.items.contains { $0.id == f.earlyID })
        XCTAssertEqual(f.system.panelPressCount, 0)
        f.system.revealedBundles.remove(f.bundle)
        f.system.allowed[f.bundle] = false
        await f.scan(at: 121)
        try f.assertOnlySource(f.earlyID)
        XCTAssertFalse(try XCTUnwrap(f.model.panelItems.first).isPending)
        XCTAssertTrue(f.system.restoredBundles.isEmpty)
        XCTAssertEqual(f.system.allowed[f.bundle], false)
        XCTAssertNil(f.system.maintenanceTimer)
    }

    func testDeniedStartupSourceRequiresExplicitNoValueAndFreshNodeBeforeRehiding() async throws {
        let f = try Fixture(includePeer: true)
        defer { f.dispose() }
        let both = try await completeStartupWithPeer(f)
        f.observeRefreshes()
        try await f.denyStartupOwner()
        XCTAssertEqual(f.model.panelItems.map(\.id), [f.peer])
        XCTAssertEqual(f.model.desiredNativeAssessmentBundles, both)

        // A peer returning noValue says nothing about the denied owner.
        f.system.enumerationOwners = [f.peerOwner]
        f.system.noValuePIDs = [f.peerOwner.pid]
        await f.scan(at: 121)
        XCTAssertTrue(f.system.restoredBundles.isEmpty)
        XCTAssertEqual(f.system.allowed[f.bundle], false)
        XCTAssertEqual(f.model.panelItems.map(\.id), [f.peer])

        f.system.enumerationOwners = nil
        f.system.noValuePIDs = [f.pid]
        await f.scan(at: 122)
        XCTAssertEqual(f.hiddenAtRefresh, [both, both, both])
        XCTAssertEqual(f.system.restoredBundles, [f.bundle])
        XCTAssertEqual(f.system.managedBundles, [f.peer])
        XCTAssertEqual(f.model.desiredNativeAssessmentBundles, [f.peer])
        XCTAssertFalse(f.model.items.contains { $0.id == f.earlyID })
        let missing = try XCTUnwrap(f.model.items.first { $0.bundleIdentifier == f.bundle })
        XCTAssertTrue(missing.isAwaitingDiscovery)
        XCTAssertFalse(f.model.trayDiscoveryConnectionFailed(id: missing.id))

        // Repeated empty reads neither rearm the short retries nor authorize
        // a hidden row. The existing low-frequency discovery timer survives.
        let initialReads = f.refreshTimes.count
        for now in stride(from: 124.0, through: 152.0, by: 2.0) {
            try await f.fire(at: now)
            XCTAssertEqual(f.model.panelItems.map(\.id), [f.peer])
            XCTAssertEqual(f.system.allowed[f.bundle], true)
            XCTAssertEqual(f.system.allowed[f.peer], false)
            XCTAssertEqual(f.system.restoredBundles, [f.bundle])
        }
        let retryReads = f.refreshTimes.count - initialReads
        XCTAssertTrue((1...4).contains(retryReads), "Unexpected retry times \(f.refreshTimes)")
        try await f.fire(at: 178)
        XCTAssertEqual(f.refreshTimes.count, initialReads + retryReads)
        XCTAssertTrue(f.hiddenAtRefresh.dropFirst(initialReads).allSatisfy { $0 == [f.peer] })
        XCTAssertEqual(f.system.panelPressCount, 0)
        XCTAssertEqual(f.system.displayAssessmentReleases, 0)

        f.system.noValuePIDs = []
        let peerIdentity = try XCTUnwrap(f.system.identities[f.peer])
        f.installSource(f.freshID, reliable: true)
        f.system.identities[f.peer] = peerIdentity
        try await f.fire(at: 190)
        XCTAssertEqual(f.refreshTimes.count, initialReads + retryReads + 1)
        XCTAssertEqual(f.hiddenAtRefresh.last, [f.peer])
        XCTAssertEqual(f.system.managedBundles, both)
        XCTAssertEqual(f.model.desiredNativeAssessmentBundles, both)
        XCTAssertEqual(Set(f.model.panelItems.map(\.id)), [f.freshID, f.peer])
        XCTAssertFalse(f.model.items.contains { $0.id == f.earlyID })
        XCTAssertFalse(f.model.panelItems.contains(where: \.isPending))
        XCTAssertEqual(f.system.allowed[f.bundle], false)
        XCTAssertNil(f.system.maintenanceTimer)

        f.system.beforePanelPress = {
            XCTAssertEqual(f.system.revealedBundles, [f.bundle])
            XCTAssertEqual(f.system.allowed[f.peer], false)
            XCTAssertEqual(f.system.snapshots.map(\.id), [f.freshID])
        }
        f.model.showIconPanelFromControl()
        f.model.activatePanelItem(id: f.freshID)
        await f.model.waitForTestingOperations()
        XCTAssertEqual(f.system.panelPressCount, 1)
        XCTAssertNil(f.model.panelActivationError)
        XCTAssertEqual(f.system.rehiddenBundles, [f.bundle])
        XCTAssertEqual(f.system.restoredBundles, [f.bundle])
        XCTAssertEqual(f.system.allowed[f.bundle], false)
        XCTAssertEqual(f.system.allowed[f.peer], false)
    }

    func testFreshSourceBeforeNoValueRetiresTheDeniedStartupOwner() async throws {
        let f = try Fixture()
        defer { f.dispose() }
        try await f.completeStartup()
        try await f.denyStartupOwner()
        f.installSource(f.freshID, reliable: true)
        await f.scan(at: 121)
        try f.assertOnlySource(f.freshID)
        f.system.snapshots = []
        f.system.noValuePIDs = [f.pid]
        await f.scan(at: 122)
        f.assertUninterruptedHide()
        try f.assertOnlySource(f.freshID)
        XCTAssertFalse(try XCTUnwrap(f.model.panelItems.first).isPending)
        XCTAssertNil(f.system.maintenanceTimer)
        try f.assertSavedChoice()
    }

    func testNoValueFromReusedPIDCannotReleasePreviouslyDeniedStartupOwner() async throws {
        let f = try Fixture()
        defer { f.dispose() }
        try await f.completeStartup()
        try await f.denyStartupOwner()
        // The PID is identical, but the next workspace snapshot already
        // belongs to a different process. No launch notification is needed.
        f.system.identities = [f.freshID: .init(id: f.freshID, pid: f.pid,
            bundleIdentifier: f.bundle, launchTime: 121)]
        f.system.noValuePIDs = [f.pid]
        await f.scan(at: 122)
        XCTAssertTrue(f.system.restoredBundles.isEmpty)
        XCTAssertEqual(f.system.allowed[f.bundle], false)
        XCTAssertEqual(f.model.desiredNativeAssessmentBundles, [f.bundle])
        XCTAssertTrue(f.model.panelItems.isEmpty)
        XCTAssertFalse(f.model.items.contains { $0.id == f.earlyID })
        let missing = try XCTUnwrap(f.model.items.first { $0.bundleIdentifier == f.bundle })
        XCTAssertTrue(missing.isAwaitingDiscovery)
        XCTAssertFalse(f.model.trayDiscoveryConnectionFailed(id: missing.id))
        try f.assertSavedChoice()
    }

    func testOwnerChangeDuringNoValueReadCannotReleaseNewProcessBeforeNotification() async throws {
        let f = try Fixture()
        defer { f.dispose() }
        try await f.completeStartup()
        try await f.denyStartupOwner()
        f.system.noValuePIDs = [f.pid]
        f.system.beforeScan = {
            f.system.identities = [f.freshID: .init(id: f.freshID, pid: f.pid,
                bundleIdentifier: f.bundle, launchTime: 121)]
        }
        await f.scan(at: 122)
        XCTAssertTrue(f.system.restoredBundles.isEmpty)
        XCTAssertEqual(f.system.allowed[f.bundle], false)
        XCTAssertTrue(f.model.panelItems.isEmpty)
        XCTAssertEqual(f.system.panelPressCount, 0)
    }

    func testDenialAfterSuccessfulStartupClickStillAllowsOneTargetedRediscovery() async throws {
        let f = try Fixture()
        defer { f.dispose() }
        try await f.completeStartup()
        try await f.activateStartupRow(denyRevealedRead: false)
        XCTAssertEqual(f.system.panelPressCount, 1)
        XCTAssertEqual(f.system.panelStatusReadCount, 1)
        XCTAssertNil(f.model.panelActivationError)
        XCTAssertFalse(f.model.isPanelPresented)
        let ordinary = try XCTUnwrap(f.system.snapshots.first)
        XCTAssertEqual(ordinary.id, f.earlyID)
        XCTAssertFalse(ordinary.startupObservation)
        XCTAssertTrue(ordinary.hasReliableGeometry)
        try f.assertOnlySource(ordinary.id)

        // This denial is for the ordinary node returned by the successful
        // reveal, after the original geometryless source has been retired.
        f.system.snapshots = []
        try await f.denyStartupOwner()
        try await f.assertOneRediscoveryAfterNoValue()
        XCTAssertEqual(f.system.panelPressCount, 1)
        XCTAssertEqual(f.system.rehiddenBundles, [f.bundle])
    }

    func testDeniedRevealedReadDoesNotPressAndCanRediscoverAfterPanelCloses() async throws {
        let f = try Fixture()
        defer { f.dispose() }
        try await f.completeStartup()
        try await f.activateStartupRow(denyRevealedRead: true)
        XCTAssertEqual(f.system.panelPressCount, 0)
        XCTAssertEqual(f.system.panelStatusReadCount, 0)
        XCTAssertNotNil(f.model.panelActivationError)
        XCTAssertTrue(f.model.isPanelPresented)
        XCTAssertTrue(f.model.panelItems.isEmpty)
        XCTAssertFalse(f.model.items.contains { $0.id == f.earlyID })
        let denied = try XCTUnwrap(f.model.items.first { $0.bundleIdentifier == f.bundle })
        XCTAssertTrue(denied.isAwaitingDiscovery)
        XCTAssertTrue(f.model.trayDiscoveryConnectionFailed(id: denied.id))

        // Even a positive empty-root response cannot release this target
        // underneath the panel that still owns the failed click.
        f.system.noValuePIDs = [f.pid]
        await f.scan(at: 120)
        XCTAssertTrue(f.model.isPanelPresented)
        XCTAssertTrue(f.model.panelItems.isEmpty)
        XCTAssertTrue(f.system.restoredBundles.isEmpty)
        XCTAssertEqual(f.system.allowed[f.bundle], false)
        f.model.closeIconPanel()
        try await f.assertOneRediscoveryAfterNoValue()
        XCTAssertEqual(f.system.panelPressCount, 0)
        XCTAssertEqual(f.system.rehiddenBundles, [f.bundle])
    }

    func testMissingPeerAtStartupExhaustionDoesNotPreventIndependentDenialRecovery() async throws {
        let f = try Fixture(includePeer: true)
        defer { f.dispose() }
        f.model.noteRunningApplications([f.owner, f.peerOwner])
        f.system.managedBundles = [f.bundle, f.peer]
        f.system.allowed = [f.bundle: false, f.peer: false]
        f.installSource(f.earlyID, reliable: false, startupObservation: true)
        f.system.identities[f.peer] = .init(id: f.peer, pid: f.peerOwner.pid,
            bundleIdentifier: f.peer, launchTime: f.peerOwner.launchTime)
        await f.scan(at: 101)
        f.system.snapshots = []
        for time in [110.0, 113, 119] { try await f.fire(at: time) }
        XCTAssertNotNil(f.defaults.string(forKey: "nativeStartupEnvironment.v1"))
        try f.assertOnlySource(f.earlyID)
        XCTAssertEqual(f.system.restoredBundles, [f.peer])
        XCTAssertEqual(f.system.managedBundles, [f.bundle])

        f.system.ownerReadFailures = [.init(owner: f.owner, error: MenuBarClientRecoveryPolicy.apiDisabledError)]
        await f.scan(at: 120)
        XCTAssertTrue(f.model.panelItems.isEmpty)
        XCTAssertEqual(f.system.restoredBundles, [f.peer])
        f.system.ownerReadFailures = []
        f.system.noValuePIDs = [f.pid]
        for time in [122.0, 124] {
            await f.scan(at: time)
            XCTAssertEqual(f.system.restoredBundles, [f.peer, f.bundle])
            XCTAssertTrue(f.model.desiredNativeAssessmentBundles.isEmpty)
            XCTAssertTrue(f.model.panelItems.isEmpty)
            XCTAssertEqual(f.system.allowed[f.peer], true)
            XCTAssertEqual(f.system.allowed[f.bundle], true)
        }
        XCTAssertEqual(f.system.displayAssessmentReleases, 0)
    }

    func testFailedPostUnlockDisplayReadRehidesHealthyPeerBeforeRetrying() async throws {
        let f = try Fixture(includePeer: true)
        defer { f.dispose() }
        let both = try await completeStartupWithPeer(f)
        f.system.uptime = 118
        f.model.screenLayoutDidChange()
        f.system.uptime = 118.25
        f.model.setDesktopSessionAvailableForTesting(false)
        f.system.uptime = 120
        let replacement = MenuBarOwner(pid: f.pid, bundleIdentifier: f.bundle, name: "Replacement", launchTime: 120)
        let peer = try XCTUnwrap(f.system.identities[f.peer])
        f.installSource(f.freshID, reliable: true, epoch: replacement.launchTime)
        f.system.identities[f.peer] = peer
        let fresh = try XCTUnwrap(f.system.snapshots.first)
        f.system.snapshots = []
        f.model.noteRunningApplications([replacement, f.peerOwner])
        f.model.setDesktopSessionAvailableForTesting(true)
        try await f.fire(at: 122)
        XCTAssertEqual(f.model.panelItems.map(\.id), [f.peer])

        var reads = 0
        let peerSource = MenuBarItemSnapshot(id: f.peer, processIdentifier: peer.pid, name: "Peer", ownerName: "Peer",
            bundleIdentifier: f.peer, frame: .zero, hasReliableGeometry: false, canMove: true, detail: "",
            persistentIdentity: false, ownIdentifier: nil)
        f.system.beforeScan = {
            if f.model.isRefreshing { reads += 1 }
            if reads == 1 { throw MenuBarAccessError.scanTimedOut(scannedOwners: 0, totalOwners: 2, elapsed: 0.1) }
            // Neither process publishes its status item while concealed.
            f.system.snapshots = [fresh, peerSource].filter { f.system.allowed[$0.bundleIdentifier ?? ""] == true }
        }
        try await f.fire(at: 123)
        XCTAssertEqual(reads, 1)
        XCTAssertFalse(f.system.displayAssessmentReleased)
        XCTAssertTrue(f.system.managedBundles.contains(f.peer))
        XCTAssertEqual(f.system.allowed[f.peer], false)
        XCTAssertNotNil(f.system.maintenanceTimer)
        for time in stride(from: 125.0, through: 187.0, by: 2.0) {
            guard f.system.maintenanceTimer != nil else { break }
            try await f.fire(at: time)
        }
        XCTAssertTrue((3...5).contains(reads))
        XCTAssertEqual(Set(f.model.panelItems.map(\.id)), [f.freshID, f.peer])
        XCTAssertFalse(f.model.panelItems.contains(where: \.isPending))
        XCTAssertEqual(f.system.managedBundles, both)
        XCTAssertEqual(f.system.allowed, [f.bundle: false, f.peer: false])
        XCTAssertNil(f.system.maintenanceTimer)
    }

    @MainActor
    private final class Fixture {
        let bundle = "org.example.StartupConcealed"
        let peer = "org.example.StartupPeer"
        let pid = ProcessInfo.processInfo.processIdentifier + 1
        let earlyID = "session:early"
        let freshID = "session:fresh"
        let system = MenuTidyTestEnvironment()
        let model: MenuTidyModel
        let suite: String
        let defaults: UserDefaults
        var hiddenDuringRecovery: [Bool] = []
        var replaceDuringRecovery = false
        var refreshTimes: [TimeInterval] = []
        var hiddenAtRefresh: [Set<String>] = []
        var owner: MenuBarOwner {
            MenuBarOwner(pid: pid, bundleIdentifier: bundle, name: "Fixture", launchTime: 90)
        }
        var peerOwner: MenuBarOwner {
            MenuBarOwner(pid: pid + 1, bundleIdentifier: peer, name: "Peer", launchTime: 91)
        }

        init(startLocked: Bool = false, includePeer: Bool = false) throws {
            let suite = "dev.hdh.MenuTidy.tests.concealed-startup.\(UUID().uuidString)"
            self.suite = suite
            defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defaults.set(true, forKey: "hasCompletedSetup")
            defaults.set(true, forKey: "startupApplyPending")
            for key in ["periodicApplyPending", "shortcutEnabled", "autoCollapse"] {
                defaults.set(false, forKey: key)
            }
            var choices = NativeTrayChoices(existing: [bundle: .collapsible])
            if includePeer { choices.set(bundle: peer, group: .collapsible) }
            defaults.set(try JSONEncoder().encode(choices), forKey: "nativeTrayChoices.v1")
            system.uptime = 100
            system.desktopSessionAvailable = !startLocked
            system.nativeStartupRecoveryEnabled = true
            system.nativeAssessmentAuthoritative = true
            system.runningBundles = choices.hiddenBundles
            system.allowed[bundle] = true
            model = MenuTidyModel(testing: system, defaults: defaults)
            system.beforeScan = { [weak self] in
                guard let self, self.model.isRefreshing, self.system.uptime == 110 else { return }
                self.hiddenDuringRecovery.append(self.system.managedBundles.contains(self.bundle) &&
                    self.system.allowed[self.bundle] == false)
                if self.replaceDuringRecovery {
                    self.replaceDuringRecovery = false
                    self.installSource(self.freshID, reliable: true)
                }
            }
        }

        func confirmHide() {
            system.managedBundles.insert(bundle)
            system.allowed[bundle] = false
        }

        func completeStartup() async throws {
            model.noteRunningApplications([owner])
            try await publishStartupObservation()
            try await scanWhileConcealed()
            try await recover()
            assertUninterruptedHide()
            try assertOnlySource(earlyID)
            XCTAssertFalse(try XCTUnwrap(model.panelItems.first).isPending)
            XCTAssertNil(system.maintenanceTimer)
        }

        func denyStartupOwner() async throws {
            XCTAssertTrue(system.snapshots.isEmpty)
            system.ownerReadFailures = [.init(owner: owner, error: MenuBarClientRecoveryPolicy.apiDisabledError)]
            await scan(at: 120)
            system.ownerReadFailures = []
            XCTAssertTrue(system.restoredBundles.isEmpty)
            XCTAssertEqual(system.allowed[bundle], false)
            XCTAssertFalse(model.items.contains { $0.id == earlyID })
            let denied = try XCTUnwrap(model.items.first { $0.bundleIdentifier == bundle })
            XCTAssertTrue(denied.isAwaitingDiscovery)
            XCTAssertTrue(model.trayDiscoveryConnectionFailed(id: denied.id))
        }

        func activateStartupRow(denyRevealedRead: Bool) async throws {
            system.uptime = 115
            let id = try XCTUnwrap(model.panelItems.first).id
            var revealedAtScan: [Bool] = []
            system.beforeScan = {
                XCTAssertTrue(self.system.snapshots.isEmpty)
                let revealed = self.system.revealedBundles.contains(self.bundle)
                revealedAtScan.append(revealed)
                guard revealed else { return }
                XCTAssertEqual(self.system.allowed[self.bundle], true)
                if denyRevealedRead {
                    self.system.ownerReadFailures = [.init(owner: self.owner,
                        error: MenuBarClientRecoveryPolicy.apiDisabledError)]
                } else {
                    // Keep the same ID so this checks the model's handoff
                    // without simulating AX selection of a different node.
                    self.installSource(id, reliable: true)
                }
            }
            model.showIconPanelFromControl()
            model.activatePanelItem(id: id)
            await model.waitForTestingOperations()
            system.beforeScan = nil
            system.ownerReadFailures = []
            XCTAssertEqual(revealedAtScan, [false, true])
            XCTAssertNil(model.positionRecoveryMessage)
            XCTAssertEqual(system.rehiddenBundles, [bundle])
            XCTAssertTrue(system.revealedBundles.isEmpty)
            XCTAssertTrue(system.restoredBundles.isEmpty)
            XCTAssertEqual(system.allowed[bundle], false)
            XCTAssertEqual(system.managedBundles, [bundle])
        }

        func assertOneRediscoveryAfterNoValue() async throws {
            XCTAssertFalse(model.isPanelPresented)
            XCTAssertTrue(system.snapshots.isEmpty)
            system.noValuePIDs = [pid]
            for time in [122.0, 124] {
                await scan(at: time)
                XCTAssertEqual(system.restoredBundles, [bundle])
                XCTAssertEqual(system.allowed[bundle], true)
                XCTAssertTrue(system.managedBundles.isEmpty)
                XCTAssertTrue(model.desiredNativeAssessmentBundles.isEmpty)
                XCTAssertFalse(model.items.contains { $0.id == earlyID })
                XCTAssertTrue(model.panelItems.isEmpty)
                let row = try XCTUnwrap(model.items.first { $0.bundleIdentifier == bundle })
                XCTAssertTrue(row.isAwaitingDiscovery)
                XCTAssertFalse(model.trayDiscoveryConnectionFailed(id: row.id))
            }
            XCTAssertEqual(system.displayAssessmentReleases, 0)
            XCTAssertNotNil(system.maintenanceTimer)
            try assertSavedChoice()
        }

        func observeRefreshes() {
            system.beforeScan = { [weak self] in
                guard let self, self.model.isRefreshing else { return }
                self.refreshTimes.append(self.system.uptime)
                self.hiddenAtRefresh.append(self.system.managedBundles.filter { self.system.allowed[$0] == false })
            }
        }

        @discardableResult
        func addSibling(at time: TimeInterval = 103) -> MenuBarOwner {
            system.uptime = time
            let sibling = MenuBarOwner(pid: pid + 1, bundleIdentifier: bundle, name: "Helper", launchTime: time)
            system.identities["session:helper"] = .init(id: "session:helper", pid: sibling.pid,
                bundleIdentifier: bundle, launchTime: sibling.launchTime)
            return sibling
        }

        func publishStartupObservation() async throws {
            XCTAssertTrue(model.panelItems.isEmpty)
            confirmHide()
            installSource(earlyID, reliable: false, startupObservation: true)
            await scan(at: 101)
            try assertOnlySource(earlyID)
            XCTAssertFalse(try XCTUnwrap(model.panelItems.first).isPending)
            XCTAssertTrue(system.visibilityBatches.isEmpty)
            system.snapshots = []
        }

        func scanWhileConcealed() async throws {
            XCTAssertTrue(system.snapshots.isEmpty)
            await scan(at: 102)
            try assertOnlySource(earlyID)
        }

        func assertSurvivesEmptyScans() async throws {
            system.snapshots = []
            try await scanWhileConcealed()
            try await recover()
            assertUninterruptedHide()
            try assertOnlySource(earlyID)
            XCTAssertFalse(try XCTUnwrap(model.panelItems.first).isPending)
            XCTAssertNil(system.maintenanceTimer)
            await scan(at: 113)
            try assertOnlySource(earlyID)
            try assertSavedChoice()
        }

        func installSource(_ id: String, reliable: Bool, startupObservation: Bool = false, epoch: TimeInterval = 90) {
            system.identities = [id: .init(id: id, pid: pid, bundleIdentifier: bundle, launchTime: epoch)]
            system.snapshots = [MenuBarItemSnapshot(id: id, processIdentifier: pid, name: "Fixture",
                ownerName: "Fixture", bundleIdentifier: bundle,
                frame: reliable ? CGRect(x: 30, y: 0, width: 22, height: 22) : .zero,
                hasReliableGeometry: reliable, canMove: true, detail: "", persistentIdentity: false,
                ownIdentifier: nil, presentationIdentity: .application(bundle: bundle),
                startupObservation: startupObservation)]
        }

        func scan(at time: TimeInterval) async {
            system.uptime = time
            model.refreshMenuItems()
            await model.waitForTestingOperations()
        }

        func recover() async throws {
            try await fire(at: 110)
        }

        func fire(at time: TimeInterval) async throws {
            system.uptime = time
            try XCTUnwrap(system.maintenanceTimer).fire()
            await model.waitForTestingOperations()
        }

        func assertOnlySource(_ id: String) throws {
            XCTAssertEqual(model.items.filter { $0.bundleIdentifier == bundle }.map(\.id), [id])
            let row = try XCTUnwrap(model.panelItems.first)
            XCTAssertEqual(model.panelItems.count, 1)
            XCTAssertEqual(row.underlyingIDs, [id])
            XCTAssertEqual(row.group, .collapsible)
            XCTAssertTrue(row.canMove)
            XCTAssertFalse(row.isAwaitingDiscovery)
        }

        func assertUninterruptedHide() {
            XCTAssertEqual(hiddenDuringRecovery, [true])
            XCTAssertEqual(system.displayAssessmentReleases, 0)
            XCTAssertTrue(system.restoredBundles.isEmpty)
            XCTAssertEqual(system.allowed[bundle], false)
            XCTAssertEqual(model.desiredNativeAssessmentBundles, [bundle])
            XCTAssertEqual(model.trayPlacementOutstandingCount, 0)
            XCTAssertNotNil(defaults.string(forKey: "nativeStartupEnvironment.v1"))
        }

        func assertSavedChoice() throws {
            let data = try XCTUnwrap(defaults.data(forKey: "nativeTrayChoices.v1"))
            let choices = try JSONDecoder().decode(NativeTrayChoices.self, from: data)
            XCTAssertEqual(choices.choices, [bundle: .collapsible])
        }

        func dispose() {
            system.beforeScan = nil
            system.beforePanelPress = nil
            model.stop()
            defaults.removePersistentDomain(forName: suite)
        }
    }
}
