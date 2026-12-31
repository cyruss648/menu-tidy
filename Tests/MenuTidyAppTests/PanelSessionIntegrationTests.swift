import Foundation
import MenuTidyCore
import XCTest
@testable import MenuTidy

final class PanelSessionIntegrationTests: XCTestCase {
    @MainActor
    func testAutomaticUpdateWaitsForTrayAndUnlockedSession() async throws {
        let f = try await Fixture.make(); defer { f.dispose() }
        XCTAssertTrue(f.model.canAutomaticallyInstallUpdate)
        f.model.showIconPanelFromControl()
        XCTAssertFalse(f.model.canAutomaticallyInstallUpdate)
        f.model.closeIconPanel()
        XCTAssertTrue(f.model.canAutomaticallyInstallUpdate)
        f.model.contextMenuVisible = true
        XCTAssertFalse(f.model.canAutomaticallyInstallUpdate)
        f.model.contextMenuVisible = false
        XCTAssertTrue(f.model.canAutomaticallyInstallUpdate)
        f.model.setDesktopSessionAvailableForTesting(false)
        XCTAssertFalse(f.model.canAutomaticallyInstallUpdate)
        try await f.unlock(at: 102)
        XCTAssertTrue(f.model.canAutomaticallyInstallUpdate)
        f.system.beforePanelPress = { XCTAssertFalse(f.model.canAutomaticallyInstallUpdate) }
        await f.activate()
        f.model.closeIconPanel()
        XCTAssertTrue(f.model.canAutomaticallyInstallUpdate)
    }

    @MainActor
    func testLockedDesktopCannotOpenTheTrayOrSendANativeAction() async throws {
        let f = try await Fixture.make(); defer { f.dispose() }
        f.model.setDesktopSessionAvailableForTesting(false)
        await f.activate()
        XCTAssertFalse(f.model.isPanelPresented)
        XCTAssertEqual(f.system.panelPressCount, 0)
        XCTAssertTrue(f.system.revealedBundles.isEmpty)
        XCTAssertNil(f.model.positionRecoveryMessage)
    }

    @MainActor
    func testLockFromNativeMenuDefersCleanupUntilUnlockWithoutBlockingClassification() async throws {
        let f = try await Fixture.make(); defer { f.dispose() }
        let intent = f.defaults.data(forKey: "nativeTrayChoices.v1")
        f.system.panelPresentationStatus = {
            f.model.setDesktopSessionAvailableForTesting(false)
            return .unavailable
        }
        await f.activate()
        XCTAssertEqual(f.system.panelPressCount, 1)
        XCTAssertEqual(f.system.panelStatusReadCount, 1, "No AX closure checks after the desktop becomes unavailable")
        XCTAssertTrue(f.system.rehiddenBundles.isEmpty, "Defer preference changes while locked")
        XCTAssertNil(f.model.positionRecoveryMessage)
        XCTAssertNil(f.model.panelActivationError)
        XCTAssertFalse(f.model.isActivatingPanelItem)
        XCTAssertEqual(f.defaults.data(forKey: "nativeTrayChoices.v1"), intent)
        f.system.panelPresentationStatus = nil
        try await f.unlock(at: 102)
        XCTAssertEqual(f.system.allowed[f.bundle], false)
        XCTAssertEqual(f.system.rehiddenBundles, [f.bundle])
        XCTAssertNil(f.model.positionRecoveryMessage)
        XCTAssertEqual(f.model.trayPlacementOutstandingCount, 0)
        XCTAssertEqual(f.system.panelPressCount, 1, "Resume never replays the lock-screen command")
    }

    @MainActor
    func testOrdinaryMenuCloseRestoresHiddenState() async throws {
        let f = try await Fixture.make(); defer { f.dispose() }
        await f.activate()
        XCTAssertEqual(f.system.panelPressCount, 1)
        XCTAssertEqual(f.system.rehiddenBundles, [f.bundle])
        XCTAssertEqual(f.system.allowed[f.bundle], false)
        XCTAssertNil(f.model.positionRecoveryMessage)
        XCTAssertNil(f.model.panelActivationError)
        XCTAssertFalse(f.model.isActivatingPanelItem)
    }

    @MainActor
    func testActionWithoutANewPresentationRestoresHiddenStateWithoutAWarningOrRepeat() async throws {
        let f = try await Fixture.make(); defer { f.dispose() }
        let choice = f.defaults.data(forKey: "nativeTrayChoices.v1")
        f.system.panelPressReturnsPresentation = false
        f.model.recordPanelItemFailure(id: f.id, message: MenuBarAccessError.actionRejected.localizedMessage)

        await f.activate()

        XCTAssertEqual(f.system.panelPressCount, 1)
        XCTAssertEqual(f.system.panelVisibilityReadCount, 1)
        XCTAssertEqual(f.system.panelStatusReadCount, 0)
        XCTAssertEqual(f.system.rehiddenBundles, [f.bundle])
        XCTAssertEqual(f.system.allowed[f.bundle], false)
        XCTAssertTrue(f.system.revealedBundles.isEmpty)
        XCTAssertNil(f.model.panelActivationError)
        XCTAssertNil(f.model.trayItemErrors[f.id])
        XCTAssertNil(f.model.positionRecoveryMessage)
        XCTAssertNil(f.model.panelItemProgress)
        XCTAssertFalse(f.model.isActivatingPanelItem)
        XCTAssertTrue(f.model.trayPlacementSelectionAllowed)
        XCTAssertEqual(f.defaults.data(forKey: "nativeTrayChoices.v1"), choice)
    }

    @MainActor
    func testTransientAssessmentRehideDoesNotBlockClassificationOrRepeatPanelAction() async throws {
        let f = try await Fixture.make(); defer { f.dispose() }
        let saved = f.defaults.data(forKey: "nativeTrayChoices.v1")
        f.system.nativeAssessmentAuthoritative = true
        f.system.beforeVisibilityRead = {
            guard !f.system.rehiddenBundles.isEmpty else { return }
            f.system.allowed[f.bundle] = true
            throw MenuBarAccessError.rejected
        }
        await f.activate()
        f.model.closeIconPanel()
        XCTAssertEqual(f.system.panelPressCount, 1)
        XCTAssertTrue(f.model.nativeAssessmentActivationPending)
        XCTAssertNil(f.model.positionRecoveryMessage)
        XCTAssertTrue(f.model.trayPlacementSelectionAllowed)
        XCTAssertFalse(f.model.canAutomaticallyInstallUpdate)

        f.system.beforeVisibilityRead = nil
        f.system.allowed[f.bundle] = false
        f.model.assessmentDidRecover()
        XCTAssertFalse(f.model.nativeAssessmentActivationPending)
        XCTAssertTrue(f.model.canAutomaticallyInstallUpdate)
        XCTAssertEqual(f.system.panelPressCount, 1)
        XCTAssertEqual(f.defaults.data(forKey: "nativeTrayChoices.v1"), saved)
        XCTAssertEqual(f.model.trayPlacementOutstandingCount, 0)
    }

    @MainActor
    func testActionWithoutAPresentationStillReportsARealRehideFailure() async throws {
        let f = try await Fixture.make(); defer { f.dispose() }
        f.system.panelPressReturnsPresentation = false
        f.system.beforeRehide = { throw MenuBarAccessError.rejected }

        await f.activate()

        XCTAssertEqual(f.system.panelPressCount, 1)
        XCTAssertNil(f.model.panelActivationError)
        XCTAssertNotNil(f.model.positionRecoveryMessage)
        XCTAssertEqual(f.model.trayItemErrors[f.id], f.model.positionRecoveryMessage)
        XCTAssertEqual(f.system.allowed[f.bundle], true)
        XCTAssertEqual(f.model.trayPlacementGroup(id: f.id), .collapsible)
        XCTAssertFalse(f.model.isActivatingPanelItem)
        f.model.closeIconPanel()
        XCTAssertFalse(f.model.canAutomaticallyInstallUpdate, "A failed restore must prevent automatic restart")
    }

    @MainActor
    func testUnconfirmedPresentationCannotHideAnOpenOrUnreadableInterface() async throws {
        for visible in [true, nil] as [Bool?] {
            let f = try await Fixture.make(); defer { f.dispose() }
            f.system.panelPressReturnsPresentation = false
            f.system.panelHasVisiblePresentation = { visible }

            await f.activate()

            XCTAssertEqual(f.system.panelPressCount, 1)
            XCTAssertNil(f.model.panelActivationError, "An absent presentation token alone is not an action failure")
            XCTAssertNotNil(f.model.positionRecoveryMessage)
            XCTAssertEqual(f.model.trayItemErrors[f.id], f.model.positionRecoveryMessage)
            XCTAssertTrue(f.system.rehiddenBundles.isEmpty)
            XCTAssertTrue(f.system.revealedBundles.contains(f.bundle))
            XCTAssertEqual(f.system.allowed[f.bundle], true)
            XCTAssertFalse(f.model.isActivatingPanelItem)
        }
    }

    @MainActor
    func testUnconfirmedPresentationNeedsTwoFreshClosedReadingsToRecoverOnlyItsOwnIcon() async throws {
        for visible in [true, nil] as [Bool?] {
            let f = try await Fixture.make(withPeer: true); defer { f.dispose() }
            let choice = try XCTUnwrap(f.defaults.data(forKey: "nativeTrayChoices.v1"))
            let peerError = MenuBarAccessError.actionRejected.localizedMessage
            f.model.recordPanelItemFailure(id: f.peerID, message: peerError)
            f.system.nativeAssessmentAuthoritative = visible == true
            let warning = try await f.beginUnconfirmedPresentation(visible)
            f.system.panelHasVisiblePresentation = { false }

            await f.refresh(at: 100.9)
            XCTAssertEqual(f.system.panelVisibilityReadCount, 1)
            await f.refresh(at: 101)
            XCTAssertEqual(f.system.panelVisibilityReadCount, 2)
            f.assertStillRevealed(warning)
            await f.refresh(at: 101.2)
            XCTAssertEqual(f.system.panelVisibilityReadCount, 2, "A burst of refreshes cannot manufacture a second close")
            f.assertStillRevealed(warning)

            await f.refresh(at: 103)
            f.assertRecovered(choice)
            await f.refresh(at: 108)
            f.assertRecovered(choice)
            XCTAssertEqual(f.system.panelVisibilityReadCount, 3)
            XCTAssertEqual(f.model.trayItemErrors[f.peerID], peerError)
            XCTAssertEqual(f.system.allowed[f.peerBundle], false)
            XCTAssertEqual(f.system.managedBundles, [f.bundle, f.peerBundle])
        }
    }

    @MainActor
    func testOpenOrUnreadableRecheckDiscardsThePreviousClosedReading() async throws {
        for visible in [true, nil] as [Bool?] {
            let f = try await Fixture.make(); defer { f.dispose() }
            let choice = try XCTUnwrap(f.defaults.data(forKey: "nativeTrayChoices.v1"))
            let warning = try await f.beginUnconfirmedPresentation(nil)
            f.system.panelHasVisiblePresentation = { false }
            await f.refresh(at: 101)
            f.assertStillRevealed(warning)
            f.system.panelHasVisiblePresentation = { visible }
            await f.refresh(at: 103)
            f.assertStillRevealed(warning)

            f.system.panelHasVisiblePresentation = { false }
            await f.refresh(at: 108)
            XCTAssertEqual(f.system.panelVisibilityReadCount, 4)
            f.assertStillRevealed(warning)
            await f.refresh(at: 118)
            XCTAssertEqual(f.system.panelVisibilityReadCount, 5)
            f.assertRecovered(choice)
        }
    }

    @MainActor
    func testTimedOutScanCannotSupplyAClosedReadingOrDiscardThePendingReveal() async throws {
        let f = try await Fixture.make(); defer { f.dispose() }
        let choice = try XCTUnwrap(f.defaults.data(forKey: "nativeTrayChoices.v1"))
        let warning = try await f.beginUnconfirmedPresentation(true)
        f.system.panelHasVisiblePresentation = { false }
        f.system.beforeScan = { throw MenuBarAccessError.scanTimedOut(scannedOwners: 1, totalOwners: 2, elapsed: 3) }
        await f.refresh(at: 101)
        XCTAssertNotNil(f.model.managementError)
        XCTAssertEqual(f.system.panelVisibilityReadCount, 1)
        f.assertStillRevealed(warning)

        f.system.beforeScan = nil
        await f.refresh(at: 103)
        XCTAssertNil(f.model.managementError)
        XCTAssertEqual(f.system.panelVisibilityReadCount, 2)
        f.assertStillRevealed(warning)
        await f.refresh(at: 108)
        XCTAssertEqual(f.system.panelVisibilityReadCount, 3)
        f.assertRecovered(choice)
    }

    @MainActor
    func testReplacementOwnerCannotInheritAClosedReadingEvenDuringTheFinalCheck() async throws {
        for duringCheck in [false, true] {
            let f = try await Fixture.make(withPeer: true); defer { f.dispose() }
            let choice = try XCTUnwrap(f.defaults.data(forKey: "nativeTrayChoices.v1"))
            let warning = try await f.beginUnconfirmedPresentation(nil)
            f.system.panelHasVisiblePresentation = { false }
            await f.refresh(at: 101)
            XCTAssertEqual(f.system.panelVisibilityReadCount, 2)
            f.assertStillRevealed(warning)

            let replacement = ObservedItemGroupHistory.Identity(id: f.id, pid: 501, bundleIdentifier: f.bundle, launchTime: 20)
            if duringCheck {
                f.system.panelHasVisiblePresentation = {
                    f.system.identities[f.id] = replacement
                    return false
                }
            } else {
                f.system.identities[f.id] = replacement
            }
            await f.refresh(at: 103)
            XCTAssertEqual(f.system.identities[f.id], replacement)
            XCTAssertTrue(f.system.rehiddenBundles.isEmpty)
            XCTAssertEqual(f.system.allowed[f.bundle], true)
            XCTAssertEqual(f.system.allowed[f.peerBundle], false)
            XCTAssertFalse(f.system.restoredBundles.contains(f.peerBundle))
            XCTAssertEqual(f.system.panelPressCount, 1)
            XCTAssertEqual(f.defaults.data(forKey: "nativeTrayChoices.v1"), choice)
        }
    }

    @MainActor
    func testFailedDelayedRehideKeepsTheRecoveryErrorAndNeverRestoresOtherIcons() async throws {
        let f = try await Fixture.make(withPeer: true); defer { f.dispose() }
        let choice = try XCTUnwrap(f.defaults.data(forKey: "nativeTrayChoices.v1"))
        let warning = try await f.beginUnconfirmedPresentation(true)
        f.system.panelHasVisiblePresentation = { false }
        var attempts = 0
        f.system.beforeRehide = {
            attempts += 1
            throw MenuBarAccessError.rejected
        }

        await f.refresh(at: 101)
        XCTAssertEqual(attempts, 0)
        f.assertStillRevealed(warning)
        await f.refresh(at: 103)
        XCTAssertEqual(attempts, 1)
        let error = try XCTUnwrap(f.model.positionRecoveryMessage)
        XCTAssertNotEqual(error, warning)
        f.assertStillRevealed(error)
        XCTAssertEqual(f.system.allowed[f.peerBundle], false)
        XCTAssertEqual(f.defaults.data(forKey: "nativeTrayChoices.v1"), choice)
    }

    @MainActor
    func testMaintenanceRecoversAnUnconfirmedPresentationWithoutScanningOrRepeatingThePress() async throws {
        let f = try await Fixture.make(); defer { f.dispose() }
        let choice = try XCTUnwrap(f.defaults.data(forKey: "nativeTrayChoices.v1"))
        let warning = try await f.beginUnconfirmedPresentation(nil)
        f.system.panelHasVisiblePresentation = { false }
        var scans = 0
        f.system.beforeScan = { scans += 1 }

        try await f.fire(at: 101)
        XCTAssertEqual(f.system.panelVisibilityReadCount, 2)
        f.assertStillRevealed(warning)
        try await f.fire(at: 103)
        XCTAssertEqual(f.system.panelVisibilityReadCount, 3)
        f.assertRecovered(choice)
        XCTAssertEqual(scans, 0, "The maintenance timer only checks the pending presentation")
    }

    @MainActor
    func testRejectedOrUnsupportedActionStillShowsItsErrorAndDoesNotRepeat() async throws {
        for error in [MenuBarAccessError.actionRejected, .actionUnavailable] {
            let f = try await Fixture.make(); defer { f.dispose() }
            f.system.beforePanelPress = { throw error }

            await f.activate()

            XCTAssertEqual(f.system.panelPressCount, 1)
            XCTAssertEqual(f.model.panelActivationError, error.localizedMessage)
            XCTAssertEqual(f.model.trayItemErrors[f.id], error.localizedMessage)
            XCTAssertNil(f.model.positionRecoveryMessage)
            XCTAssertEqual(f.system.rehiddenBundles, [f.bundle])
            XCTAssertEqual(f.system.allowed[f.bundle], false)
            XCTAssertFalse(f.model.isActivatingPanelItem)
        }
    }

    @MainActor
    func testLockDuringNoPresentationCheckDefersRecoveryWithoutReplayingTheAction() async throws {
        let f = try await Fixture.make(); defer { f.dispose() }
        f.system.panelPressReturnsPresentation = false
        f.system.panelHasVisiblePresentation = {
            f.model.setDesktopSessionAvailableForTesting(false)
            return false
        }

        await f.activate()

        XCTAssertTrue(f.system.rehiddenBundles.isEmpty)
        XCTAssertNil(f.model.panelActivationError)
        XCTAssertNil(f.model.positionRecoveryMessage)
        XCTAssertNil(f.model.trayItemErrors[f.id])
        XCTAssertFalse(f.model.isActivatingPanelItem)
        f.system.panelHasVisiblePresentation = nil
        try await f.unlock(at: 102)
        XCTAssertEqual(f.system.panelPressCount, 1)
        XCTAssertEqual(f.system.rehiddenBundles, [f.bundle])
        XCTAssertEqual(f.system.allowed[f.bundle], false)
        XCTAssertNil(f.model.positionRecoveryMessage)
    }

    @MainActor
    func testLockAndUnlockDuringPressCannotPublishAnOldPresentationOrReplayTheAction() async throws {
        let f = try await Fixture.make(); defer { f.dispose() }
        f.system.beforePanelPress = {
            f.model.setDesktopSessionAvailableForTesting(false)
            f.model.setDesktopSessionAvailableForTesting(true)
        }
        await f.activate()
        XCTAssertEqual(f.system.panelStatusReadCount, 0)
        XCTAssertNil(f.model.positionRecoveryMessage)
        XCTAssertNil(f.model.panelActivationError)
        try await f.fire(at: 102)
        XCTAssertEqual(f.system.panelPressCount, 1)
        XCTAssertEqual(f.system.allowed[f.bundle], false)
        XCTAssertNil(f.model.positionRecoveryMessage)
    }

    @MainActor
    func testRealCleanupFailureRemainsVisibleAndRetainsSavedChoice() async throws {
        let f = try await Fixture.make(); defer { f.dispose() }
        f.system.beforeRehide = { throw MenuBarAccessError.rejected }
        await f.activate()
        XCTAssertNotNil(f.model.positionRecoveryMessage)
        XCTAssertEqual(f.system.allowed[f.bundle], true)
        XCTAssertEqual(f.model.trayPlacementGroup(id: f.id), .collapsible)
        XCTAssertFalse(f.model.isActivatingPanelItem)
    }

    @MainActor
    func testLockDuringHiddenVerificationDefersWithoutLosingTheRecovery() async throws {
        let f = try await Fixture.make(); defer { f.dispose() }
        var interrupted = false
        f.system.beforeVisibilityRead = {
            if f.system.allowed[f.bundle] == false, !interrupted {
                interrupted = true
                f.model.setDesktopSessionAvailableForTesting(false)
            }
        }
        await f.activate()
        XCTAssertTrue(interrupted)
        XCTAssertNil(f.model.positionRecoveryMessage)
        XCTAssertNil(f.model.panelActivationError)
        XCTAssertFalse(f.model.isActivatingPanelItem)
        f.system.beforeVisibilityRead = nil
        try await f.unlock(at: 102)
        XCTAssertEqual(f.system.allowed[f.bundle], false)
        XCTAssertNil(f.model.positionRecoveryMessage)
        XCTAssertEqual(f.model.trayPlacementOutstandingCount, 0)
        XCTAssertEqual(f.system.panelPressCount, 1)
    }

    @MainActor
    func testRelockDuringResumeVerificationKeepsRecoveryForTheNextUnlock() async throws {
        let f = try await Fixture.make(); defer { f.dispose() }
        f.system.panelPresentationStatus = {
            f.model.setDesktopSessionAvailableForTesting(false)
            return .unavailable
        }
        await f.activate()
        f.system.panelPresentationStatus = nil
        f.system.beforeVisibilityRead = { f.model.setDesktopSessionAvailableForTesting(false) }
        try await f.unlock(at: 102)
        XCTAssertFalse(f.model.desktopSessionAvailable)
        XCTAssertNil(f.model.positionRecoveryMessage)
        f.system.beforeVisibilityRead = nil
        try await f.unlock(at: 104)
        XCTAssertEqual(f.system.allowed[f.bundle], false)
        XCTAssertEqual(f.model.trayPlacementOutstandingCount, 0)
        XCTAssertNil(f.model.positionRecoveryMessage)
        XCTAssertNil(f.model.managementError)
        XCTAssertEqual(f.system.panelPressCount, 1)
    }

    @MainActor
    func testRecoveryFailureCanBeExplicitlyRestoredWithoutLeavingAHiddenBusyGate() async throws {
        let f = try await Fixture.make(); defer { f.dispose() }
        f.system.panelPresentationStatus = {
            f.model.setDesktopSessionAvailableForTesting(false)
            return .unavailable
        }
        await f.activate()
        f.system.panelPresentationStatus = nil
        f.system.beforeRehide = { throw MenuBarAccessError.rejected }
        try await f.unlock(at: 102)
        XCTAssertNotNil(f.model.positionRecoveryMessage)
        f.system.beforeRehide = nil
        f.model.retryPositionRecovery()
        await f.model.waitForTestingOperations()
        XCTAssertNil(f.model.positionRecoveryMessage)
        XCTAssertTrue(f.model.trayPlacementSelectionAllowed)
        XCTAssertEqual(f.system.allowed[f.bundle], true)
        f.model.closeIconPanel()
        XCTAssertTrue(f.model.canAutomaticallyInstallUpdate, "Successful recovery must unblock installation")
    }

    @MainActor
    func testDepartedOwnerCannotTransferTheOldMenuProofToANewProcess() async throws {
        let f = try await Fixture.make(); defer { f.dispose() }
        f.system.panelPresentationStatus = {
            f.model.setDesktopSessionAvailableForTesting(false)
            return .unavailable
        }
        await f.activate()
        f.system.panelPresentationStatus = nil
        f.system.identities[f.id] = ObservedItemGroupHistory.Identity(id: f.id, pid: 501,
            bundleIdentifier: f.bundle, launchTime: 20)
        try await f.unlock(at: 102)
        XCTAssertEqual(f.system.allowed[f.bundle], true)
        XCTAssertNil(f.model.positionRecoveryMessage)
        XCTAssertTrue(f.model.trayPlacementSelectionAllowed)
        XCTAssertEqual(f.system.panelPressCount, 1)
        XCTAssertTrue(f.model.items.first(where: { $0.id == f.id })?.isPending == true)
    }

    @MainActor
    func testFirstClickImmediatelyAfterUnlockRunsOnceWithoutClosingTheTrayFirst() async throws {
        let f = try await Fixture.make(); defer { f.dispose() }
        await f.lockFromMenu()
        f.model.setDesktopSessionAvailableForTesting(true)
        f.model.showIconPanelFromControl()
        for _ in 0..<3 { f.model.activatePanelItem(id: f.id, useNativeAction: true) }
        XCTAssertEqual(f.model.pendingPanelItemID, f.id)
        XCTAssertNotNil(f.model.panelRecoveryProgress)
        XCTAssertEqual(f.system.panelPressCount, 1)
        XCTAssertTrue(f.model.isPanelPresented)
        try await f.fire(at: 102)
        XCTAssertEqual(f.system.panelPressCount, 2, "Only the new explicit click runs after recovery")
        XCTAssertNil(f.model.pendingPanelItemID)
        XCTAssertNil(f.model.panelRecoveryProgress)
        XCTAssertNil(f.model.positionRecoveryMessage)
        XCTAssertNil(f.model.panelActivationError)
        XCTAssertEqual(f.system.allowed[f.bundle], false)
    }

    @MainActor
    func testOpenTrayDoesNotBlockInterruptedMenuRecoveryEvenWithoutANewClick() async throws {
        let f = try await Fixture.make(); defer { f.dispose() }
        await f.lockFromMenu()
        f.model.setDesktopSessionAvailableForTesting(true)
        f.model.showIconPanelFromControl()
        try await f.fire(at: 102)
        XCTAssertTrue(f.model.isPanelPresented)
        XCTAssertEqual(f.system.allowed[f.bundle], false)
        XCTAssertEqual(f.system.panelPressCount, 1)
        XCTAssertTrue(f.model.trayPlacementSelectionAllowed)
        XCTAssertNil(f.model.positionRecoveryMessage)
    }

    @MainActor
    func testClickWhileResumeRefreshIsRunningIsAcceptedAndDispatchedAfterItsCompletion() async throws {
        let f = try await Fixture.make(); defer { f.dispose() }
        await f.lockFromMenu()
        f.model.setDesktopSessionAvailableForTesting(true)
        f.model.showIconPanelFromControl()
        var clicked = false
        f.system.beforeScan = {
            if !clicked {
                clicked = true
                XCTAssertTrue(f.model.isRefreshing)
                XCTAssertFalse(f.model.panelItemActionsDisabled)
                f.model.activatePanelItem(id: f.id, useNativeAction: true)
                XCTAssertEqual(f.model.pendingPanelItemID, f.id)
            }
        }
        try await f.fire(at: 102)
        XCTAssertTrue(clicked)
        XCTAssertEqual(f.system.panelPressCount, 2)
        XCTAssertNil(f.model.pendingPanelItemID)
        XCTAssertNil(f.model.positionRecoveryMessage)
    }

    @MainActor
    func testClosingTheTrayCancelsTheWaitingClickButStillRestoresTheIcon() async throws {
        let f = try await Fixture.make(); defer { f.dispose() }
        await f.lockFromMenu()
        f.model.setDesktopSessionAvailableForTesting(true)
        f.model.showIconPanelFromControl()
        f.model.activatePanelItem(id: f.id, useNativeAction: true)
        XCTAssertEqual(f.model.pendingPanelItemID, f.id)
        f.model.closeIconPanel()
        XCTAssertNil(f.model.pendingPanelItemID)
        try await f.fire(at: 102)
        XCTAssertEqual(f.system.panelPressCount, 1)
        XCTAssertEqual(f.system.allowed[f.bundle], false)
    }

    @MainActor
    func testFailedRecoveryDoesNotDispatchTheWaitingClick() async throws {
        let f = try await Fixture.make(); defer { f.dispose() }
        await f.lockFromMenu()
        f.model.setDesktopSessionAvailableForTesting(true)
        f.model.showIconPanelFromControl()
        f.model.activatePanelItem(id: f.id, useNativeAction: true)
        f.system.beforeRehide = { throw MenuBarAccessError.rejected }
        try await f.fire(at: 102)
        XCTAssertEqual(f.system.panelPressCount, 1)
        XCTAssertNil(f.model.pendingPanelItemID)
        XCTAssertNotNil(f.model.positionRecoveryMessage)
    }

    @MainActor
    func testRestartDuringResumeCannotInheritTheWaitingClick() async throws {
        let f = try await Fixture.make(); defer { f.dispose() }
        await f.lockFromMenu()
        f.model.setDesktopSessionAvailableForTesting(true)
        f.model.showIconPanelFromControl()
        f.model.activatePanelItem(id: f.id, useNativeAction: true)
        f.system.identities[f.id] = ObservedItemGroupHistory.Identity(id: f.id, pid: 501,
            bundleIdentifier: f.bundle, launchTime: 20)
        try await f.fire(at: 102)
        XCTAssertEqual(f.system.panelPressCount, 1)
        XCTAssertNil(f.model.pendingPanelItemID)
        XCTAssertNotNil(f.model.panelActivationError)
    }

    @MainActor
    func testOpenTrayDefersAutomaticApplicationWithoutRepeatingTheSuccessfulResumeScan() async throws {
        let f = try await Fixture.make(); defer { f.dispose() }
        f.model.periodicApplyPendingEnabled = true
        await f.lockFromMenu()
        f.model.setDesktopSessionAvailableForTesting(true)
        f.model.showIconPanelFromControl()
        var refreshes = 0
        f.system.beforeScan = { if f.model.isRefreshing { refreshes += 1 } }
        try await f.fire(at: 102)
        XCTAssertTrue(f.model.isPanelPresented)
        XCTAssertEqual(refreshes, 1)
        f.model.closeIconPanel()
        try await f.fire(at: 103)
        XCTAssertEqual(refreshes, 1)
        XCTAssertEqual(f.system.panelPressCount, 1)
    }

    @MainActor
    func testOldResumeCannotConsumeANewClickAfterAnotherLockAndUnlock() async throws {
        let f = try await Fixture.make(); defer { f.dispose() }
        await f.lockFromMenu()
        f.model.setDesktopSessionAvailableForTesting(true)
        f.model.showIconPanelFromControl()
        var relocked = false
        f.system.beforeScan = {
            if !relocked {
                relocked = true
                f.model.setDesktopSessionAvailableForTesting(false)
                f.model.setDesktopSessionAvailableForTesting(true)
                f.model.showIconPanelFromControl()
                f.model.activatePanelItem(id: f.id, useNativeAction: true)
            }
        }
        try await f.fire(at: 102)
        XCTAssertEqual(f.system.panelPressCount, 1)
        XCTAssertEqual(f.model.pendingPanelItemID, f.id)
        try await f.fire(at: 104)
        XCTAssertEqual(f.system.panelPressCount, 2)
        XCTAssertNil(f.model.pendingPanelItemID)
        XCTAssertNil(f.model.positionRecoveryMessage)
        XCTAssertNil(f.model.panelActivationError)
    }

    @MainActor
    func testDisplayChangeDuringResumeRetriesDiscoveryAndKeepsTheWaitingClick() async throws {
        let fixture = try await Fixture.make()
        defer {
            fixture.system.beforeScan = nil
            fixture.dispose()
        }
        await fixture.lockFromMenu()
        fixture.model.setDesktopSessionAvailableForTesting(true)
        fixture.model.showIconPanelFromControl()
        fixture.model.activatePanelItem(id: fixture.id, useNativeAction: true)
        var scans = 0
        fixture.system.beforeScan = {
            scans += 1
            if scans == 1 { fixture.model.screenLayoutDidChange() }
        }

        try await fixture.fire(at: 102)
        XCTAssertEqual(fixture.system.panelPressCount, 1)
        XCTAssertEqual(fixture.model.pendingPanelItemID, fixture.id)
        XCTAssertNil(fixture.model.positionRecoveryMessage)

        try await fixture.fire(at: 103)
        XCTAssertEqual(fixture.system.panelPressCount, 2)
        XCTAssertNil(fixture.model.pendingPanelItemID)
        XCTAssertNil(fixture.model.positionRecoveryMessage)
        XCTAssertEqual(fixture.system.allowed[fixture.bundle], false)
    }

    @MainActor
    func testFailedResumeScanShowsRecoveryActionInsteadOfWaitingForever() async throws {
        let f = try await Fixture.make(); defer { f.dispose() }
        await f.lockFromMenu()
        f.model.setDesktopSessionAvailableForTesting(true)
        f.model.showIconPanelFromControl()
        f.model.activatePanelItem(id: f.id, useNativeAction: true)
        f.system.beforeScan = { throw MenuBarAccessError.scanTimedOut(scannedOwners: 0, totalOwners: 1, elapsed: 1) }
        try await f.fire(at: 102)
        XCTAssertEqual(f.system.panelPressCount, 1)
        XCTAssertNil(f.model.pendingPanelItemID)
        XCTAssertNil(f.model.panelRecoveryProgress)
        XCTAssertNotNil(f.model.positionRecoveryMessage)
        XCTAssertNotNil(f.model.panelError)
        f.system.beforeScan = nil
        f.model.retryPositionRecovery()
        await f.model.waitForTestingOperations()
        XCTAssertNil(f.model.positionRecoveryMessage)
        XCTAssertNil(f.model.panelError)
        XCTAssertTrue(f.model.trayPlacementSelectionAllowed)
    }

    @MainActor
    private final class Fixture {
        let suite = "dev.hdh.MenuTidy.tests.panel-session.\(UUID().uuidString)"
        let bundle = "org.example.LockFromMenu"
        let id = "session:lock-menu"
        let peerBundle = "org.example.Unrelated"
        let peerID = "session:unrelated"
        let defaults: UserDefaults
        let system = MenuTidyTestEnvironment()
        let model: MenuTidyModel

        private init(withPeer: Bool) throws {
            defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defaults.set(true, forKey: "hasCompletedSetup")
            defaults.set(false, forKey: "shortcutEnabled")
            defaults.set(false, forKey: "startupApplyPending")
            defaults.set(false, forKey: "periodicApplyPending")
            var choices: [String: ItemVisibility] = [bundle: .collapsible]
            if withPeer { choices[peerBundle] = .collapsible }
            defaults.set(try JSONEncoder().encode(NativeTrayChoices(existing: choices)), forKey: "nativeTrayChoices.v1")
            system.uptime = 100
            system.snapshots = [MenuBarItemSnapshot(id: id, processIdentifier: 501, name: "Lock menu", ownerName: "Lock menu",
                bundleIdentifier: bundle, frame: CGRect(x: 20, y: 0, width: 22, height: 22), hasReliableGeometry: true,
                canMove: true, detail: "", persistentIdentity: false, ownIdentifier: nil)]
            system.identities[id] = ObservedItemGroupHistory.Identity(id: id, pid: 501, bundleIdentifier: bundle, launchTime: 10)
            if withPeer {
                system.snapshots.append(MenuBarItemSnapshot(id: peerID, processIdentifier: 502, name: "Peer", ownerName: "Peer",
                    bundleIdentifier: peerBundle, frame: CGRect(x: 50, y: 0, width: 22, height: 22), hasReliableGeometry: true,
                    canMove: true, detail: "", persistentIdentity: false, ownIdentifier: nil))
                system.identities[peerID] = ObservedItemGroupHistory.Identity(id: peerID, pid: 502,
                    bundleIdentifier: peerBundle, launchTime: 10)
            }
            model = MenuTidyModel(testing: system, defaults: defaults)
        }

        static func make(withPeer: Bool = false) async throws -> Fixture {
            let f = try Fixture(withPeer: withPeer)
            f.model.applyPendingTrayPlacements()
            await f.model.waitForTestingOperations()
            XCTAssertEqual(f.system.allowed[f.bundle], false)
            if withPeer { XCTAssertEqual(f.system.allowed[f.peerBundle], false) }
            return f
        }

        func activate() async {
            model.showIconPanelFromControl()
            model.activatePanelItem(id: id, useNativeAction: true)
            await model.waitForTestingOperations()
        }

        func beginUnconfirmedPresentation(_ visible: Bool?) async throws -> LocalizedMessage {
            system.panelPressReturnsPresentation = false
            system.panelHasVisiblePresentation = { visible }
            await activate()
            model.closeIconPanel()
            let warning = try XCTUnwrap(model.positionRecoveryMessage)
            XCTAssertEqual(system.panelVisibilityReadCount, 1)
            assertStillRevealed(warning)
            return warning
        }

        func refresh(at uptime: TimeInterval) async {
            system.uptime = uptime
            model.refreshMenuItems()
            await model.waitForTestingOperations()
        }

        func assertStillRevealed(_ warning: LocalizedMessage, file: StaticString = #filePath, line: UInt = #line) {
            XCTAssertEqual(model.positionRecoveryMessage, warning, file: file, line: line)
            XCTAssertEqual(model.trayItemErrors[id], warning, file: file, line: line)
            XCTAssertFalse(model.trayPlacementSelectionAllowed, file: file, line: line)
            XCTAssertFalse(model.canAutomaticallyInstallUpdate, file: file, line: line)
            XCTAssertEqual(system.revealedBundles, [bundle], file: file, line: line)
            XCTAssertEqual(system.allowed[bundle], true, file: file, line: line)
            XCTAssertTrue(system.rehiddenBundles.isEmpty, file: file, line: line)
            XCTAssertTrue(system.restoredBundles.isEmpty, file: file, line: line)
            XCTAssertEqual(system.panelPressCount, 1, file: file, line: line)
        }

        func assertRecovered(_ choice: Data, file: StaticString = #filePath, line: UInt = #line) {
            XCTAssertNil(model.positionRecoveryMessage, file: file, line: line)
            XCTAssertNil(model.trayItemErrors[id], file: file, line: line)
            XCTAssertNil(model.panelActivationError, file: file, line: line)
            XCTAssertTrue(model.trayPlacementSelectionAllowed, file: file, line: line)
            XCTAssertTrue(model.canAutomaticallyInstallUpdate, file: file, line: line)
            XCTAssertEqual(model.trayPlacementGroup(id: id), .collapsible, file: file, line: line)
            XCTAssertEqual(model.trayPlacementOutstandingCount, 0, file: file, line: line)
            XCTAssertEqual(system.rehiddenBundles, [bundle], file: file, line: line)
            XCTAssertTrue(system.revealedBundles.isEmpty, file: file, line: line)
            XCTAssertTrue(system.restoredBundles.isEmpty, file: file, line: line)
            XCTAssertEqual(system.allowed[bundle], false, file: file, line: line)
            XCTAssertEqual(system.panelPressCount, 1, file: file, line: line)
            XCTAssertEqual(defaults.data(forKey: "nativeTrayChoices.v1"), choice, file: file, line: line)
        }

        func lockFromMenu() async {
            system.panelPresentationStatus = {
                self.model.setDesktopSessionAvailableForTesting(false)
                return .unavailable
            }
            await activate()
            system.panelPresentationStatus = nil
        }

        func unlock(at uptime: TimeInterval) async throws {
            model.setDesktopSessionAvailableForTesting(true)
            try await fire(at: uptime)
        }

        func fire(at uptime: TimeInterval) async throws {
            system.uptime = uptime
            try XCTUnwrap(system.maintenanceTimer).fire()
            await model.waitForTestingOperations()
        }

        func dispose() {
            system.panelPresentationStatus = nil
            system.panelHasVisiblePresentation = nil
            system.beforePanelPress = nil
            system.beforeRehide = nil
            system.beforeScan = nil
            model.stop()
            defaults.removePersistentDomain(forName: suite)
        }
    }
}
