import ApplicationServices
import Foundation
import XCTest
@testable import MenuTidy

final class MenuBarStartupSourcesTests: XCTestCase {
    func testReadsOnlyCanonicalSourceAndKeepsAnOptionalIdentifier() throws {
        let identifiers: [CFTypeRef] = ["stable-id" as CFString, NSNull(), try boxed(.attributeUnsupported), try boxed(.noValue)]
        for identifier in identifiers {
            let f = Fixture()
            f.itemReply = (.success, [kAXMenuBarItemRole as CFString, identifier])
            let result = f.capture()
            XCTAssertEqual(result.attemptedCount, 1)
            XCTAssertEqual(result.deniedCount, 0)
            XCTAssertEqual(result.sources.count, 1)
            let source = try XCTUnwrap(result.sources.first)
            XCTAssertEqual(source.owner.pid, f.owner.pid)
            XCTAssertEqual(source.owner.launchTime, f.owner.launchTime)
            XCTAssertTrue(CFEqual(source.element, f.child))
            XCTAssertEqual(source.identifier, identifier as? String)
            XCTAssertEqual(f.attributes, [
                [kAXExtrasMenuBarAttribute, kAXMenuBarAttribute],
                [kAXRoleAttribute, kAXChildrenAttribute],
                [kAXRoleAttribute, kAXIdentifierAttribute]
            ])
        }
    }

    func testNeverContactsSelfUnlistedSystemAmbiguousOrStaleOwners() {
        let f = Fixture()
        let other = "org.example.Other"
        for owners in [
            [f.makeOwner(pid: ProcessInfo.processInfo.processIdentifier)],
            [f.makeOwner(pid: 0)], [f.makeOwner(launch: .nan)], [f.makeOwner(launch: 0)],
            [f.makeOwner(bundle: nil)], [f.makeOwner(bundle: other)],
            [f.makeOwner(bundle: "com.apple.controlcenter")],
            [f.owner, f.makeOwner(pid: 1_000_002)],
            [f.owner, f.makeOwner(bundle: other)]
        ] {
            let result = f.capture(owners: owners)
            XCTAssertTrue(result.sources.isEmpty)
            XCTAssertEqual(result.attemptedCount, 0)
        }
        f.current = false
        XCTAssertTrue(f.capture().sources.isEmpty)
        f.current = true
        f.trusted = false
        XCTAssertTrue(f.capture().sources.isEmpty)
        XCTAssertTrue(f.attributes.isEmpty)
    }

    func testRejectsApplicationMenuForeignPIDMalformedRootAndNonSingletonChildren() {
        let f = Fixture()
        f.appReply = (.success, [f.root, f.root])
        XCTAssertTrue(f.capture().sources.isEmpty)
        f.appReply = (.success, [f.root, NSNumber(value: 1)])
        XCTAssertTrue(f.capture().sources.isEmpty)
        f.appReply = (.success, [NSNull(), NSNull()])
        XCTAssertTrue(f.capture().sources.isEmpty)
        f.appReply = nil
        for node in [f.root, f.child] {
            f.foreignNode = node
            XCTAssertTrue(f.capture().sources.isEmpty)
        }
        f.foreignNode = nil
        f.rootReply = (.success, [kAXGroupRole as CFString, [f.child] as CFArray])
        XCTAssertTrue(f.capture().sources.isEmpty)
        let invalidChildren: [CFTypeRef] = [NSNull(), [] as CFArray, [NSNull()] as CFArray,
            [f.child, f.child] as CFArray, [f.child as CFTypeRef, NSNull()] as CFArray, [f.root] as CFArray]
        for children in invalidChildren {
            f.rootReply = (.success, [kAXMenuBarRole as CFString, children])
            XCTAssertTrue(f.capture().sources.isEmpty)
        }
        f.rootReply = nil
        f.itemReply = (.success, [kAXButtonRole as CFString, NSNull()])
        XCTAssertTrue(f.capture().sources.isEmpty)
        f.itemReply = (.success, [kAXMenuBarItemRole as CFString, NSNumber(value: 1)])
        XCTAssertTrue(f.capture().sources.isEmpty)
    }

    func testFailedAttributesDoNotBecomeAnonymousIdentitiesOrHideDenials() throws {
        let f = Fixture()
        for error: AXError in [.apiDisabled, .cannotComplete, .invalidUIElement] {
            let value = try boxed(error)
            f.appReply = (error, [])
            let direct = f.capture()
            XCTAssertTrue(direct.sources.isEmpty)
            XCTAssertEqual(direct.deniedCount, error == .apiDisabled ? 1 : 0)
            f.appReply = nil
            f.itemReply = (.success, [kAXMenuBarItemRole as CFString, value])
            let nested = f.capture()
            XCTAssertTrue(nested.sources.isEmpty)
            XCTAssertEqual(nested.deniedCount, error == .apiDisabled ? 1 : 0)
        }
        f.itemReply = (.success, [kAXMenuBarItemRole as CFString])
        XCTAssertTrue(f.capture().sources.isEmpty)
        f.itemReply = nil
        f.appReply = (.success, [f.root, try boxed(.cannotComplete)])
        XCTAssertTrue(f.capture().sources.isEmpty)
    }

    func testIdentifierOnlyFailureMayUseSessionIdentityButRequiredValuesStillFail() throws {
        let f = Fixture()
        let error = try boxed(.failure)
        f.itemReply = (.success, [kAXMenuBarItemRole as CFString, error])
        let result = f.capture()
        XCTAssertEqual(result.sources.count, 1)
        XCTAssertNil(result.sources.first?.identifier)
        XCTAssertLessThan(f.timeouts[0], 0.055)
        XCTAssertGreaterThan(f.timeouts[0], 0.05)
        XCTAssertTrue(f.timeouts.dropFirst().allSatisfy { $0 < 0.006 })
        f.itemReply = (.success, [error, NSNull()])
        XCTAssertTrue(f.capture().sources.isEmpty)
        f.itemReply = nil
        f.appReply = (.success, [f.root, error])
        XCTAssertTrue(f.capture().sources.isEmpty)
        f.appReply = nil
        f.rootReply = (.success, [kAXMenuBarRole as CFString, error])
        XCTAssertTrue(f.capture().sources.isEmpty)
        f.rootReply = nil
        var point = CGPoint.zero
        let malformed = try XCTUnwrap(AXValueCreate(.cgPoint, &point))
        f.itemReply = (.success, [kAXMenuBarItemRole as CFString, malformed])
        XCTAssertTrue(f.capture().sources.isEmpty)
    }

    func testFirstDenialStopsOptionalReadsAtApplicationRootOrItem() throws {
        let denied = try boxed(.apiDisabled)
        for read in 1...3 {
            let f = Fixture()
            switch read {
            case 1: f.appReply = (.apiDisabled, [])
            case 2: f.rootReply = (.success, [denied, [f.child] as CFArray])
            default: f.itemReply = (.success, [kAXMenuBarItemRole as CFString, denied])
            }
            let result = f.capture(owners: f.candidates)
            XCTAssertEqual(result.attemptedCount, 1)
            XCTAssertEqual(result.deniedCount, 1)
            XCTAssertTrue(result.sources.isEmpty)
            XCTAssertEqual(f.targets, Array(repeating: f.owner.pid, count: read))
        }
    }

    func testDenialAfterOneSuccessfulOwnerPreventsContactingTheThird() throws {
        let f = Fixture()
        let owners = f.candidates
        let denied = try boxed(.apiDisabled)
        f.afterRead = { fixture in
            if fixture.attributes.count == 4 {
                fixture.appReply = (.success, [fixture.root, denied])
            }
        }
        let result = f.capture(owners: owners)
        XCTAssertEqual(result.attemptedCount, 2)
        XCTAssertEqual(result.deniedCount, 1)
        XCTAssertEqual(result.sources.map(\.owner.pid), [owners[0].pid])
        XCTAssertEqual(f.targets, [owners[0].pid, owners[0].pid, owners[0].pid, owners[1].pid])
    }

    func testLocalReadFailuresDoNotSuppressTheNextEligibleOwner() {
        let f = Fixture()
        let owners = f.candidates
        f.afterRead = { fixture in
            switch fixture.attributes.count {
            case 1: fixture.appReply = (.cannotComplete, [])
            case 2: fixture.appReply = (.noValue, [])
            default: fixture.appReply = nil
            }
        }
        let result = f.capture(owners: owners)
        XCTAssertEqual(result.attemptedCount, 3)
        XCTAssertEqual(result.deniedCount, 0)
        XCTAssertEqual(result.sources.map(\.owner.pid), [owners[2].pid])
        XCTAssertEqual(f.targets, [owners[0].pid, owners[1].pid, owners[2].pid, owners[2].pid, owners[2].pid])
    }

    func testSharedDeadlineStopsMidOwnerAndCancellationAlsoDiscardsPriorSources() {
        for cancel in [false, true] {
            for stopAt in 4...6 {
                let f = Fixture()
                let owners = f.candidates
                f.afterRead = { fixture in
                    guard fixture.attributes.count == stopAt else { return }
                    if cancel { fixture.cancelled = true } else { fixture.now = 101 }
                }
                let result = f.capture(owners: owners, deadline: 101)
                XCTAssertEqual(result.attemptedCount, 2)
                XCTAssertEqual(result.deniedCount, 0)
                XCTAssertEqual(result.sources.map(\.owner.pid), cancel ? [] : [owners[0].pid])
                XCTAssertEqual(f.targets, Array(repeating: owners[0].pid, count: 3)
                    + Array(repeating: owners[1].pid, count: stopAt - 3))
            }
        }
    }

    func testEveryMessageSharesTheDeadlineAndLateResponsesCannotPublish() {
        let f = Fixture()
        for deadline: TimeInterval in [.infinity, .nan, 99, 100] {
            XCTAssertEqual(f.capture(deadline: deadline).attemptedCount, 0)
        }
        XCTAssertTrue(f.attributes.isEmpty)
        let other = f.makeOwner(pid: 1_000_002, bundle: "org.example.Second")
        f.afterRead = { $0.now += 0.001 }
        let result = f.capture(owners: [f.owner, other], deadline: 100.0055)
        XCTAssertEqual(result.attemptedCount, 2)
        XCTAssertEqual(result.sources.map(\.owner.pid), [f.owner.pid])
        XCTAssertEqual(f.timeouts.count, 6)
        XCTAssertTrue(f.timeouts.allSatisfy { $0 > 0 && $0 < 0.006 })
        XCTAssertLessThan(f.timeouts.last ?? 1, 0.00051)
        XCTAssertEqual(f.capture(deadline: f.now).attemptedCount, 0)
        XCTAssertEqual(f.timeouts.count, 6)
    }

    func testCancellationOwnerReplacementAndTrustRevocationInvalidateCaptures() {
        let f = Fixture()
        f.cancelled = true
        XCTAssertEqual(f.capture().attemptedCount, 0)
        f.cancelled = false
        f.afterRead = { fixture in
            if fixture.attributes.count == 4 { fixture.cancelled = true }
        }
        let other = f.makeOwner(pid: 1_000_002, bundle: "org.example.Second")
        XCTAssertTrue(f.capture(owners: [f.owner, other]).sources.isEmpty)
        XCTAssertEqual(f.attributes.count, 4)
        f.cancelled = false
        f.afterRead = { $0.current = false }
        XCTAssertTrue(f.capture().sources.isEmpty)
        f.current = true
        f.afterRead = { $0.trusted = false }
        XCTAssertTrue(f.capture().sources.isEmpty)
    }

    private func boxed(_ error: AXError) throws -> AXValue {
        var value = error
        return try XCTUnwrap(AXValueCreate(.axError, &value))
    }

    /// Inert local references supply distinct CF identities. All attribute,
    /// process, permission and time queries are handled by the fixture.
    private final class Fixture {
        typealias Reply = (AXError, [CFTypeRef])
        let root = AXUIElementCreateApplication(ProcessInfo.processInfo.processIdentifier)
        let child = AXUIElementCreateSystemWide()
        var owner: MenuBarOwner { makeOwner() }
        var candidates: [MenuBarOwner] {
            [owner, makeOwner(pid: 1_000_002, bundle: "org.example.Second"),
             makeOwner(pid: 1_000_003, bundle: "org.example.Third")]
        }
        var now: TimeInterval = 100
        var cancelled = false
        var trusted = true
        var current = true
        var attributes: [[String]] = []
        var targets: [pid_t] = []
        var timeouts: [Float] = []
        var foreignNode: AXUIElement?
        var appReply: Reply?
        var rootReply: Reply?
        var itemReply: Reply?
        var afterRead: ((Fixture) -> Void)?

        func makeOwner(pid: pid_t = 1_000_001, bundle: String? = "org.example.First",
                       launch: TimeInterval = 90) -> MenuBarOwner {
            MenuBarOwner(pid: pid, bundleIdentifier: bundle, name: "Fixture", launchTime: launch)
        }

        func capture(owners: [MenuBarOwner]? = nil, deadline: TimeInterval = 101) -> MenuBarStartupSources {
            var pid: pid_t = 0
            let reader = MenuBarStartupSources.Reader(
                now: { self.now }, cancelled: { self.cancelled }, trusted: { self.trusted },
                current: { _ in self.current },
                pid: { node in
                    if let foreign = self.foreignNode, CFEqual(foreign, node) { return pid + 1 }
                    return pid
                },
                copy: { target, node, names, timeout in
                    pid = target
                    self.targets.append(target)
                    self.attributes.append(names)
                    self.timeouts.append(timeout)
                    self.afterRead?(self)
                    guard let node else { return self.appReply ?? (.success, [self.root, NSNull()]) }
                    if CFEqual(self.root, node) {
                        return self.rootReply ?? (.success, [kAXMenuBarRole as CFString, [self.child] as CFArray])
                    }
                    return self.itemReply ?? (.success, [kAXMenuBarItemRole as CFString, NSNull()])
                })
            return MenuBarStartupSources.capture(owners: owners ?? [owner],
                hiddenBundles: ["org.example.First", "org.example.Second", "org.example.Third", "com.apple.controlcenter"],
                deadline: deadline, reader: reader)
        }
    }
}
