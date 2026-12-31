import Foundation
import MenuTidyCore
import XCTest
@testable import MenuTidy

final class StartupSystemLedgerTests: XCTestCase {
    private typealias Ledger = NativeSystemMenuBarVisibilityLedger
    private let host = "11D167D7-A397-40DF-850A-784394141613"
    private var hidden: Ledger.Entry {
        Ledger.Entry(key: "TextInputMenu", hostIdentifier: host, originalValue: Ledger.shownMask, mode: .hidden)
    }

    // Only in-memory receipts are used. Constructing the production store would
    // load the signed-in user's journal and preference bookmarks.
    private func canPreserve(_ entries: [Ledger.Entry], persisted: Data,
                             currentValue: Int64? = Ledger.hiddenMask) -> Bool {
        NativeSystemMenuBarVisibilityStore.canPreserveHiddenInputMenu(
            entries: Dictionary(uniqueKeysWithValues: entries.map { ($0.key, $0) }),
            hostIdentifier: host, persisted: persisted, currentValue: currentValue)
    }

    func testRequiresLiveHiddenBooleanAndMatchingReceipt() throws {
        let data = try Ledger.encode([hidden])
        XCTAssertTrue(canPreserve([hidden], persisted: data))
        XCTAssertFalse(canPreserve([hidden], persisted: data, currentValue: Ledger.shownMask))
        XCTAssertFalse(canPreserve([hidden], persisted: data, currentValue: nil))
        XCTAssertFalse(canPreserve([hidden], persisted: data, currentValue: 0x48))
        XCTAssertFalse(canPreserve([], persisted: data))
        let preexisting = Ledger.Entry(key: hidden.key, hostIdentifier: host, originalValue: Ledger.hiddenMask, mode: .hidden)
        XCTAssertFalse(canPreserve([preexisting], persisted: data))
        XCTAssertFalse(canPreserve([hidden], persisted: Data()))
        XCTAssertFalse(canPreserve([hidden], persisted: try Ledger.encode([])))
        XCTAssertFalse(canPreserve([hidden], persisted: try Ledger.encode([hidden.preparing(.restore)])))
    }

    func testNeverPreservesTemporaryOrInterruptedTransitions() throws {
        let revealed = try XCTUnwrap(hidden.preparing(.reveal).completingPending())
        let hiding = Ledger.Entry(key: hidden.key, hostIdentifier: host, originalValue: Ledger.shownMask,
                                  mode: .original, pending: .hide)
        for entry in [hiding, hidden.preparing(.reveal), revealed, revealed.preparing(.rehide), hidden.preparing(.restore)] {
            XCTAssertFalse(canPreserve([entry], persisted: try Ledger.encode([entry])))
        }
    }

    func testCannotSkipRecoveryForOtherSystemReceiptsOrAnotherHost() throws {
        let airDrop = Ledger.Entry(key: "AirDrop", hostIdentifier: host, originalValue: Ledger.shownMask, mode: .hidden)
        let both = try Ledger.encode([hidden, airDrop])
        XCTAssertFalse(canPreserve([airDrop], persisted: try Ledger.encode([airDrop])))
        XCTAssertFalse(canPreserve([hidden, airDrop], persisted: both))
        XCTAssertFalse(canPreserve([hidden], persisted: both))
        XCTAssertFalse(canPreserve([hidden, airDrop], persisted: try Ledger.encode([hidden])))

        let foreign = Ledger.Entry(key: hidden.key, hostIdentifier: "124E70DD-055D-4243-A13D-34BD61886C47",
                                   originalValue: Ledger.shownMask, mode: .hidden)
        XCTAssertFalse(canPreserve([foreign], persisted: try Ledger.encode([foreign])))
        XCTAssertFalse(canPreserve([hidden], persisted: try Ledger.encode([foreign])))
    }
}
