import Darwin
import Foundation
import XCTest
@testable import MenuTidy

final class StartupSourceContinuityTests: XCTestCase {
    @MainActor
    func testEarlyScanFailurePreservesNormalSettleDeadlineWithoutExtendingBackoff() {
        XCTAssertEqual(MenuTidyModel.startupRetryDue(now: 100.25, delay: 2, earlyCommit: 100), 101.25)
        XCTAssertEqual(MenuTidyModel.startupRetryDue(now: 101.25, delay: 2, earlyCommit: 100), 101.25)
        XCTAssertEqual(MenuTidyModel.startupRetryDue(now: 103, delay: 2, earlyCommit: 100), 103)
        XCTAssertEqual(MenuTidyModel.startupRetryDue(now: 100, delay: 0.5, earlyCommit: 100), 100.5)
        XCTAssertEqual(MenuTidyModel.startupRetryDue(now: 100, delay: 2, earlyCommit: nil), 102)
        XCTAssertEqual(MenuTidyModel.startupRetryDue(now: 100, delay: 2, earlyCommit: 110), 102)
    }

    private let bundle = "org.example.Editor"
    private let pid: pid_t = 410

    private func owner(_ bundle: String?, pid: pid_t = 410, epoch: TimeInterval = 100) -> MenuBarOwner {
        MenuBarOwner(pid: pid, bundleIdentifier: bundle, name: "Fixture", launchTime: epoch)
    }

    private func eligible(_ captured: [MenuBarOwner], _ current: [MenuBarOwner],
                          hidden: Set<String> = ["org.example.Editor"], noValue: Set<pid_t> = [410],
                          denied: Set<pid_t> = [], fresh: Set<String> = [],
                          elapsed: TimeInterval = 0.1, cancelled: Bool = false) -> Set<pid_t> {
        StartupSourceContinuity.eligiblePIDs(captured: captured, current: current,
            confirmedHidden: hidden, noValuePIDs: noValue, deniedPIDs: denied, freshBundles: fresh,
            elapsed: elapsed, cancelled: cancelled)
    }

    func testRequiresConfirmedHidingAndAnExplicitRootNoValueWithoutDenialOrFreshSource() {
        let owners = [owner(bundle)]
        XCTAssertEqual(eligible(owners, owners), [pid])
        XCTAssertTrue(eligible(owners, owners, hidden: []).isEmpty)
        XCTAssertTrue(eligible(owners, owners, hidden: ["org.example.Other"]).isEmpty)
        // A skipped root, a transport error or a missing child is not root noValue.
        XCTAssertTrue(eligible(owners, owners, noValue: []).isEmpty)
        XCTAssertTrue(eligible(owners, owners, noValue: [411]).isEmpty)
        XCTAssertTrue(eligible(owners, owners, denied: [pid]).isEmpty)
        XCTAssertTrue(eligible(owners, owners, fresh: [bundle]).isEmpty)
        XCTAssertEqual(eligible(owners, owners, denied: [411], fresh: ["org.example.Other"]), [pid])
    }

    func testOnlyTheSameProcessLifetimeInBothInventoriesCanContinue() {
        let original = [owner(bundle)]
        let replacements: [[MenuBarOwner]] = [
            [], [owner(bundle, pid: 411)], [owner(bundle, epoch: TimeInterval(100).nextUp)],
            [owner("org.example.Other")], [owner("org.example.editor")], [owner(nil)]
        ]
        for replacement in replacements {
            XCTAssertTrue(eligible(original, replacement, noValue: [pid, 411]).isEmpty)
            XCTAssertTrue(eligible(replacement, original, noValue: [pid, 411]).isEmpty)
        }
        let renamed = MenuBarOwner(pid: pid, bundleIdentifier: bundle, name: "Renamed", launchTime: 100)
        XCTAssertEqual(eligible(original, [renamed]), [pid])
    }

    func testAnyDuplicatePIDOrSiblingInEitherInventoryRejectsTheOwner() {
        let original = [owner(bundle)]
        for extra in [owner(bundle), owner(nil), owner("org.example.Other"), owner(bundle, pid: 411),
                      owner(bundle, pid: 0), owner(bundle, pid: 411, epoch: .nan)] {
            let ambiguous = original + [extra]
            XCTAssertTrue(eligible(ambiguous, original).isEmpty)
            XCTAssertTrue(eligible(original, ambiguous).isEmpty)
        }
    }

    func testInvalidProcessMetadataAndNonApplicationIdentifiersAreRejected() {
        for epoch: TimeInterval in [0, -1, .nan, .infinity, -.infinity] {
            let invalid = [owner(bundle, epoch: epoch)]
            XCTAssertTrue(eligible(invalid, invalid).isEmpty)
        }
        for invalidPID: pid_t in [0, -1] {
            let invalid = [owner(bundle, pid: invalidPID)]
            XCTAssertTrue(eligible(invalid, invalid, noValue: [invalidPID]).isEmpty)
        }
        for name in ["", "com.apple", "Com.ApplE.MenuBarAgent", "org..example", "org.example.", "bad name",
                     ".org.example", "app/bad", String(repeating: "a", count: 256)] {
            let invalid = [owner(name)]
            XCTAssertTrue(eligible(invalid, invalid, hidden: [name]).isEmpty)
        }
        // An exact, live, single-component identifier is supported by NativeTrayChoices.
        let live = [owner("Example_App")]
        XCTAssertEqual(eligible(live, live, hidden: ["Example_App"]), [pid])
    }

    func testDeadlineIncludesBothEndpointsAndCancellationAlwaysWins() {
        let owners = [owner(bundle)]
        for elapsed: TimeInterval in [0, 1.5, 3] {
            XCTAssertEqual(eligible(owners, owners, elapsed: elapsed), [pid])
            XCTAssertTrue(eligible(owners, owners, elapsed: elapsed, cancelled: true).isEmpty)
        }
        for elapsed: TimeInterval in [-0.01, TimeInterval(3).nextUp, .nan, .infinity, -.infinity] {
            XCTAssertTrue(eligible(owners, owners, elapsed: elapsed).isEmpty)
        }
    }

    func testFortyFiveSavedApplicationsAreEvaluatedIndependentlyOfOrderAndPeerFailures() {
        let captured = (1...45).map { owner("org.example.Saved\($0)", pid: pid_t($0)) }
        let hidden = Set(captured.compactMap(\.bundleIdentifier))
        let all = Set(captured.map(\.pid))
        var current = Array(captured.reversed())
        XCTAssertEqual(eligible(captured, current, hidden: hidden, noValue: all), all)
        current.removeAll { $0.pid == 4 || $0.pid == 5 }
        current.append(owner("org.example.Saved5", pid: 5, epoch: 101))
        current.append(owner("org.example.Saved6", pid: 46))
        let result = eligible(captured, current, hidden: hidden.subtracting(["org.example.Saved7"]),
                              noValue: all.subtracting([1]), denied: [2], fresh: ["org.example.Saved3"])
        XCTAssertEqual(result, all.subtracting([1, 2, 3, 4, 5, 6, 7]))
    }

    // Readiness excludes the client process itself. Keep synthetic owners
    // distinct from the test runner even when its PID changes between runs.
    private var releasePID: pid_t { ProcessInfo.processInfo.processIdentifier + 1 }

    private func releaseMatches(_ sources: [MenuBarOwner], _ current: [MenuBarOwner],
                                released: Set<String> = ["org.example.Editor"],
                                committedAt: TimeInterval = 10, committed: TimeInterval = 10,
                                observedAt: TimeInterval = 11, now: TimeInterval = 11.125) -> Bool {
        StartupReleaseReadiness(committedAt: committedAt, observedAt: observedAt, sources: sources)
            .matches(committed: committed, now: now, released: released, owners: current)
    }

    func testReleaseReadinessAcceptsCompleteSourcesThroughExactly250Milliseconds() {
        let sources = (0..<45).map { owner("org.example.Released\($0)", pid: releasePID + pid_t($0)) }
        let released = Set(sources.compactMap(\.bundleIdentifier))
        let unrelated = owner("org.example.Unrelated", pid: releasePID + 45)
        let current = [unrelated] + Array(sources.reversed())
        let ready = StartupReleaseReadiness(committedAt: 10, observedAt: 10, sources: sources)
        // Both the timer decision and the subsequent scan validate the same
        // observation against the current workspace, independently of order.
        XCTAssertTrue(ready.matches(committed: 10, now: 10, released: released, owners: current))
        XCTAssertTrue(ready.matches(committed: 10, now: 10.25, released: released, owners: current))
        XCTAssertFalse(ready.matches(committed: 10, now: TimeInterval(10.25).nextUp,
                                     released: released, owners: current))
        XCTAssertFalse(ready.matches(committed: 10, now: 10.25, released: released, owners: Array(current.dropLast())))
    }

    func testReleaseReadinessRejectsChangedCommitAndInvalidClockOrderOrValues() {
        let owners = [owner(bundle, pid: releasePID)]
        XCTAssertTrue(releaseMatches(owners, owners))
        XCTAssertFalse(releaseMatches(owners, owners, committed: TimeInterval(10).nextUp))
        XCTAssertFalse(releaseMatches(owners, owners, committedAt: TimeInterval(10).nextDown))
        XCTAssertFalse(releaseMatches(owners, owners, observedAt: 9.875, now: 10))
        XCTAssertFalse(releaseMatches(owners, owners, now: TimeInterval(11).nextDown))
        XCTAssertFalse(releaseMatches(owners, owners, committedAt: -1, committed: -1, observedAt: 0, now: 0.125))
        XCTAssertFalse(releaseMatches(owners, owners, committedAt: -2, committed: -2, observedAt: -1, now: -0.875))
        for invalid: TimeInterval in [.nan, .infinity, -.infinity] {
            XCTAssertFalse(releaseMatches(owners, owners, committedAt: invalid, committed: invalid))
            XCTAssertFalse(releaseMatches(owners, owners, observedAt: invalid))
            XCTAssertFalse(releaseMatches(owners, owners, now: invalid))
        }
    }

    func testReleaseReadinessRequiresExactlyOneSourceForEachReleasedBundle() {
        let other = "org.example.Other"
        let released: Set<String> = [bundle, other]
        let editor = owner(bundle, pid: releasePID)
        let peer = owner(other, pid: releasePID + 1)
        let owners = [editor, peer]
        XCTAssertTrue(releaseMatches(owners, owners, released: released))
        XCTAssertFalse(releaseMatches([], [], released: []))
        XCTAssertFalse(releaseMatches(owners, owners, released: [bundle]))
        XCTAssertFalse(releaseMatches([editor], owners, released: released))
        XCTAssertFalse(releaseMatches([editor, editor], owners, released: released))
        XCTAssertFalse(releaseMatches([editor, peer, peer], owners, released: released))
        XCTAssertFalse(releaseMatches([editor, owner(nil, pid: peer.pid)], owners, released: released))
        XCTAssertFalse(releaseMatches([editor, owner("org.example.New", pid: peer.pid)], owners, released: released))
        XCTAssertFalse(releaseMatches([editor, owner(other, pid: releasePID)], owners, released: released))
    }

    func testReleaseReadinessRejectsAmbiguousOrReplacedProcessEvenWhenBundleStillRuns() {
        let editor = owner(bundle, pid: releasePID)
        let sources = [editor]
        let renamed = MenuBarOwner(pid: editor.pid, bundleIdentifier: bundle, name: "Renamed", launchTime: 100)
        XCTAssertTrue(releaseMatches(sources, [renamed]))
        for sibling in [owner(bundle, pid: releasePID + 1), owner(bundle, pid: releasePID + 1, epoch: 0),
                        owner(nil, pid: releasePID), owner("org.example.Unrelated", pid: releasePID)] {
            XCTAssertFalse(releaseMatches(sources, [editor, sibling]))
        }
        XCTAssertFalse(releaseMatches(sources, []))
        XCTAssertFalse(releaseMatches(sources, [owner(bundle, pid: releasePID + 1)]))
        XCTAssertFalse(releaseMatches(sources, [owner(bundle, pid: releasePID, epoch: TimeInterval(100).nextUp)]))
        XCTAssertFalse(releaseMatches(sources, [owner("org.example.Replacement", pid: releasePID)]))
    }

    func testReleaseReadinessRefusesSystemTargetsAndInvalidOwnerMetadata() {
        for name in ["com.apple.MenuBarAgent", "Com.ApplE.controlcenter", "org..example"] {
            let owners = [owner(name, pid: releasePID)]
            XCTAssertFalse(releaseMatches(owners, owners, released: [name]))
        }
        for invalid in [owner(bundle, pid: ProcessInfo.processInfo.processIdentifier), owner(bundle, pid: 0),
                        owner(bundle, pid: releasePID, epoch: 0), owner(bundle, pid: releasePID, epoch: .infinity)] {
            XCTAssertFalse(releaseMatches([invalid], [invalid]))
        }
    }
}
