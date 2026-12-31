import XCTest
@testable import MenuTidyCore

final class MenuBarLaunchDiscoveryScheduleTests: XCTestCase {
    func testOnlyBoundedLaunchesCanBridgeMissingWorkspaceMembership() {
        var schedule = MenuBarLaunchDiscoverySchedule<String>()
        schedule.register("early", at: 100)
        schedule.registerPersistent("early", at: 100)
        schedule.registerBackground("helper", at: 100)
        schedule.registerPersistent("old", at: 100)
        XCTAssertEqual(schedule.pendingLaunches, ["early", "helper"])
        schedule.reconcile(current: ["early", "old"], observed: [])
        XCTAssertEqual(schedule.pendingLaunches, ["early"])
        XCTAssertTrue(schedule.consumeDue(at: 115))
        XCTAssertTrue(schedule.pendingLaunches.isEmpty)
        XCTAssertEqual(schedule.targets, ["early", "old"])
        schedule.reconcile(current: [], observed: [])
        XCTAssertNil(schedule.nextAttemptAt)
    }

    func testBackgroundLaunchRetiresWithoutReadingWhenItExitsEarly() {
        var schedule = MenuBarLaunchDiscoverySchedule<String>()
        schedule.registerBackground("helper", at: 100)
        schedule.registerBackground("helper", at: 104)
        XCTAssertEqual(schedule.nextAttemptAt, 105)
        XCTAssertFalse(schedule.consumeDue(at: 104))
        schedule.reconcile(current: [], observed: [])
        XCTAssertNil(schedule.nextAttemptAt)
        XCTAssertFalse(schedule.consumeDue(at: 110))
        XCTAssertTrue(schedule.takeScanPriority().isEmpty)
    }

    func testBackgroundBatchesHaveASharedDeadlineAndKeepTheirFinalScanPriority() {
        var schedule = MenuBarLaunchDiscoverySchedule<String>()
        schedule.registerBackground("first", at: 100)
        XCTAssertTrue(schedule.consumeDue(at: 105))
        XCTAssertEqual(schedule.takeScanPriority(), ["first"])
        for time in 106...134 {
            schedule.registerBackground("helper-\(time)", at: Double(time))
            XCTAssertFalse(schedule.consumeDue(at: Double(time)))
            XCTAssertEqual(schedule.nextAttemptAt, 135)
        }
        XCTAssertTrue(schedule.consumeDue(at: 135))
        XCTAssertFalse(schedule.targets.contains("first"))
        let priority = schedule.takeScanPriority()
        XCTAssertTrue(priority.contains("first"))
        XCTAssertTrue(priority.contains("helper-106"))
        XCTAssertFalse(priority.contains("helper-134"))
        XCTAssertFalse(schedule.takeScanPriority().contains("first"))
        XCTAssertEqual(schedule.nextAttemptAt, 165)
        XCTAssertTrue(schedule.consumeDue(at: 165))
        XCTAssertNil(schedule.nextAttemptAt)
    }

    func testPromptDiscoveryAndPersistentRetriesBypassBackgroundCooldown() {
        var schedule = MenuBarLaunchDiscoverySchedule<String>()
        schedule.registerBackground("helper", at: 100)
        XCTAssertTrue(schedule.consumeDue(at: 105))
        schedule.registerBackground("saved", at: 106)
        schedule.register("saved", at: 106)
        schedule.registerPersistent("late", at: 106, initialDelay: 2)
        XCTAssertEqual(schedule.nextAttemptAt, 107)
        XCTAssertTrue(schedule.consumeDue(at: 107))
        XCTAssertEqual(schedule.nextAttemptAt, 108)
        XCTAssertTrue(schedule.consumeDue(at: 108))
        schedule.reconcile(current: ["saved", "late", "helper"], observed: ["saved", "late", "helper"])
        XCTAssertNil(schedule.nextAttemptAt)
        XCTAssertTrue(schedule.takeScanPriority().isEmpty)
    }

    func testDelayedStatusCreationHasABoundedReadWindow() {
        var schedule = MenuBarLaunchDiscoverySchedule<String>()
        schedule.register("epoch-a", at: 100)
        XCTAssertEqual(schedule.nextAttemptAt, 101)
        XCTAssertFalse(schedule.consumeDue(at: 100.9))
        for (now, next) in [(101.0, 103.0), (103, 107), (107, 115)] {
            XCTAssertTrue(schedule.consumeDue(at: now))
            XCTAssertEqual(schedule.nextAttemptAt, next)
        }
        XCTAssertTrue(schedule.consumeDue(at: 115))
        XCTAssertNil(schedule.nextAttemptAt)
        XCTAssertTrue(schedule.targets.isEmpty)
        XCTAssertFalse(schedule.consumeDue(at: 1000))
    }

    func testSuccessOrTerminationRetiresOnlyThatProcessLifetime() {
        var schedule = MenuBarLaunchDiscoverySchedule<String>()
        for owner in ["old", "new", "other"] { schedule.register(owner, at: 100) }
        schedule.reconcile(current: ["new", "other"], observed: ["other"])
        XCTAssertEqual(schedule.targets, ["new"])
    }

    func testRepeatedNotificationDoesNotExtendTheRetryWindow() {
        var schedule = MenuBarLaunchDiscoverySchedule<String>()
        schedule.register("owner", at: 100)
        schedule.register("owner", at: 114)
        XCTAssertTrue(schedule.consumeDue(at: 115))
        XCTAssertNil(schedule.nextAttemptAt)
    }

    func testLongPauseCoalescesOverdueReadsInsteadOfReplayingThem() {
        var schedule = MenuBarLaunchDiscoverySchedule<String>()
        schedule.register("owner", at: 100)
        XCTAssertTrue(schedule.consumeDue(at: 114))
        XCTAssertEqual(schedule.nextAttemptAt, 115)
        XCTAssertFalse(schedule.consumeDue(at: 114))
    }

    func testNonFiniteClockCannotCreateUnboundedWork() {
        var schedule = MenuBarLaunchDiscoverySchedule<String>()
        schedule.register("owner", at: .nan)
        XCTAssertNil(schedule.nextAttemptAt)
        schedule.register("owner", at: 100)
        XCTAssertFalse(schedule.consumeDue(at: .infinity))
        XCTAssertEqual(schedule.nextAttemptAt, 101)
    }

    func testPersistentStartupOwnerRetriesUntilObservedOrTerminated() {
        var schedule = MenuBarLaunchDiscoverySchedule<String>(persistentRetryInterval: 60)
        schedule.registerPersistent("late", at: 100, initialDelay: 30)
        XCTAssertEqual(schedule.nextAttemptAt, 130)
        XCTAssertFalse(schedule.consumeDue(at: 129.9))
        XCTAssertTrue(schedule.consumeDue(at: 130))
        XCTAssertEqual(schedule.nextAttemptAt, 190)
        XCTAssertTrue(schedule.targets.contains("late"))

        schedule.reconcile(current: ["late"], observed: ["late"])
        XCTAssertTrue(schedule.targets.isEmpty)

        schedule.registerPersistent("restarted", at: 200)
        schedule.reconcile(current: [], observed: [])
        XCTAssertTrue(schedule.targets.isEmpty)
    }

    func testPersistentRegistrationDoesNotExtendItsDeadline() {
        var schedule = MenuBarLaunchDiscoverySchedule<String>(persistentRetryInterval: 60)
        schedule.registerPersistent("late", at: 100, initialDelay: 30)
        schedule.registerPersistent("late", at: 120, initialDelay: 30)
        XCTAssertEqual(schedule.nextAttemptAt, 130)
    }
}
