import ApplicationServices
import Foundation
import XCTest
@testable import MenuTidy

final class MenuBarAccessibilityTrustTests: XCTestCase {
    private let bundle = "org.example.TrayOwner"

    func testUnsupportedTargetQueriesPreserveGeneralTrustAndLeaveScopesUnknown() {
        for general in [true, false] {
            let result = MenuBarAccessibilityTrust.read(bundleIdentifier: bundle, general: general, options: nil) { _ in
                XCTFail("Unavailable target options must not fall back to a general query")
                return true
            }
            XCTAssertEqual(result.general, general)
            XCTAssertNil(result.allApplications)
            XCTAssertNil(result.target)
        }
    }

    func testEachReadChecksBothScopesWithoutPromptingOrReusingEarlierResults() {
        let options = (key: "fixture-scope", all: "fixture-all" as CFString)
        for (general, all, target) in [(true, false, false), (true, false, true), (true, true, true),
                                       (false, false, true)] {
            var requests: [[String: String]] = []
            let result = MenuBarAccessibilityTrust.read(bundleIdentifier: bundle, general: general,
                                                        options: options) { request in
                requests.append(request.mapValues { $0 as String })
                return requests.count == 1 ? all : target
            }
            XCTAssertEqual(requests, [[options.key: "fixture-all"], [options.key: bundle]])
            XCTAssertEqual(result.general, general)
            XCTAssertEqual(result.allApplications, all)
            XCTAssertEqual(result.target, target)
        }
    }

    func testOnlyAnActualRootOrChildrenDenialCanConfirmTheOriginalClientIsStillDenied() {
        for scope in [MenuBarAccessibilityTrust(general: true, allApplications: nil, target: nil),
                      MenuBarAccessibilityTrust(general: true, allApplications: false, target: true),
                      MenuBarAccessibilityTrust(general: true, allApplications: true, target: true)] {
            func result(_ extras: AXError?, _ children: AXError?) -> MenuBarDeniedOwnerCheck {
                MenuBarDeniedOwnerCheck.evaluate(trust: scope, ownerCurrent: true, withinBudget: true,
                    cancelled: false, extras: extras, children: children)
            }
            XCTAssertEqual(result(.apiDisabled, nil), .stillDenied)
            XCTAssertEqual(result(.success, .apiDisabled), .stillDenied)
            XCTAssertEqual(result(.success, .success), .readable)
            XCTAssertEqual(result(nil, nil), .unconfirmed)
            XCTAssertEqual(result(.success, nil), .unconfirmed)
            for error: AXError in [.noValue, .attributeUnsupported, .cannotComplete, .invalidUIElement] {
                XCTAssertEqual(result(error, nil), .unconfirmed)
                XCTAssertEqual(result(.success, error), .unconfirmed)
            }
        }
    }

    func testRevocationStaleOwnerTimeoutAndCancellationInvalidateBothKindsOfDenial() {
        let granted = MenuBarAccessibilityTrust(general: true, allApplications: false, target: true)
        for rootDenied in [false, true] {
            func result(_ scope: MenuBarAccessibilityTrust, current: Bool = true,
                        inTime: Bool = true, cancelled: Bool = false) -> MenuBarDeniedOwnerCheck {
                MenuBarDeniedOwnerCheck.evaluate(trust: scope, ownerCurrent: current, withinBudget: inTime,
                    cancelled: cancelled, extras: rootDenied ? .apiDisabled : .success,
                    children: rootDenied ? nil : .apiDisabled)
            }
            XCTAssertEqual(result(.init(general: false, allApplications: nil, target: nil)), .unconfirmed)
            XCTAssertEqual(result(.init(general: false, allApplications: true, target: true)), .unconfirmed)
            XCTAssertEqual(result(.init(general: true, allApplications: false, target: false)), .unconfirmed)
            XCTAssertEqual(result(granted, current: false), .unconfirmed)
            XCTAssertEqual(result(granted, inTime: false), .unconfirmed)
            XCTAssertEqual(result(granted, cancelled: true), .unconfirmed)
        }
    }
}
