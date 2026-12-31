import CoreGraphics
import Foundation
import XCTest
@testable import MenuTidy

/// Synthetic window metadata only. No AX calls or screen capture.
final class MenuBarPresentationWindowsTests: XCTestCase {
    private func window(_ number: UInt32, pid: Int32 = 41, x: CGFloat = 100,
                        layer: Int = 0, alpha: Double = 1) -> [String: Any] {
        [
            kCGWindowOwnerPID as String: NSNumber(value: pid),
            kCGWindowNumber as String: NSNumber(value: number),
            kCGWindowBounds as String: CGRect(x: x, y: 12, width: 320, height: 190).dictionaryRepresentation,
            kCGWindowLayer as String: NSNumber(value: layer),
            kCGWindowAlpha as String: NSNumber(value: alpha)
        ]
    }

    private func inventory(_ windows: [[String: Any]]) -> MenuBarPresentationWindows {
        MenuBarPresentationWindows(windows, ownerPIDs: [41, 42])
    }

    func testCustomPopupFromSourceOrDelegateBlocksClosureUntilItDisappears() {
        let before = inventory([window(1), window(2, pid: 42)])
        for pid: Int32 in [41, 42] {
            let popup = inventory([window(1), window(3, pid: pid, layer: 101)])
            XCTAssertFalse(popup.excludesNewWindows(since: before, delayed: false))
            XCTAssertFalse(popup.excludesNewWindows(since: before, delayed: true))
        }
        let closed = inventory([window(9, pid: 43, layer: 101), window(1)])
        XCTAssertTrue(closed.excludesNewWindows(since: before, delayed: true))
    }

    func testReuseOfWindowNumberCannotProveClosureForDelayedChecks() {
        let before = inventory([window(1)])
        for replacement in [window(1, pid: 42), window(1, x: 150), window(1, layer: 101), window(1, alpha: 0.5)] {
            let now = inventory([replacement])
            XCTAssertTrue(now.excludesNewWindows(since: before, delayed: false))
            XCTAssertFalse(now.excludesNewWindows(since: before, delayed: true))
        }
        XCTAssertTrue(inventory([window(1)]).excludesNewWindows(since: before, delayed: true))
    }

    func testIncompleteOrDuplicateMetadataCannotAuthorizeDelayedClosure() {
        let valid = inventory([window(1)])
        var incomplete = window(1)
        incomplete.removeValue(forKey: kCGWindowAlpha as String)
        for bad in [inventory([incomplete]), inventory([window(1), window(1)]), inventory([window(1, alpha: .nan)])] {
            XCTAssertFalse(bad.excludesNewWindows(since: valid, delayed: true))
            XCTAssertFalse(valid.excludesNewWindows(since: bad, delayed: true))
        }
    }
}
