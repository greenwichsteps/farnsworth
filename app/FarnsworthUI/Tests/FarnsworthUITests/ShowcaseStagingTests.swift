import XCTest

#if DEBUG  // Reached only from the DEBUG showcase launch (final review, 2026-12-18).
@testable import FarnsworthUI

/// The sample mailbox's staging arguments for the site's Accounts shots (www/site-refresh-design.md):
/// account colors, and an account paused by Focus without a real Focus.
final class ShowcaseStagingTests: XCTestCase {
    func testColorsParseKnownAccountsAndColors() {
        XCTAssertEqual(ShowcaseStaging.colors("showcase-personal=blue,showcase-work=orange"),
                       ["showcase-personal": .blue, "showcase-work": .orange])
    }

    func testColorsDropUnknownAccountsAndColors() {
        XCTAssertEqual(ShowcaseStaging.colors("showcase-personal=chartreuse,someone=blue,showcase-work=teal"),
                       ["showcase-work": .teal])
    }

    func testPauseNamesOnlySampleAccounts() {
        XCTAssertEqual(ShowcaseStaging.pause("showcase-work,real-account").paused, ["showcase-work"])
    }

    func testEmptyArgumentsStageNothing() {
        XCTAssertTrue(ShowcaseStaging.colors("").isEmpty)
        XCTAssertEqual(ShowcaseStaging.pause(""), .none)
    }
}
#endif
