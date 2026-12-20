import XCTest
@testable import FarnsworthUI

/// A message shows its own subject only when it differs from the conversation's title (founder,
/// 2026-11-28, another Mac mail app's way). Reply and forward prefixes do not count as a difference.
final class MessageSubjectTests: XCTestCase {
    private let title = "2,000+ wines up to 20% off"

    func testTheSameSubjectIsNotShown() {
        XCTAssertNil(ReadingPaneModel.ownSubject("2,000+ wines up to 20% off", title: title))
    }

    func testReplyAndForwardPrefixesAreNotADifference() {
        XCTAssertNil(ReadingPaneModel.ownSubject("Re: 2,000+ wines up to 20% off", title: title))
        XCTAssertNil(ReadingPaneModel.ownSubject("RE: Fwd: re:  2,000+ wines up to 20% off ", title: title))
        XCTAssertNil(ReadingPaneModel.ownSubject("FW: 2,000+ wines up to 20% off", title: "Re: " + title))
    }

    func testCaseAndSpacingAreNotADifference() {
        XCTAssertNil(ReadingPaneModel.ownSubject("2,000+  WINES up to 20% off", title: title))
    }

    func testARenamedReplyShowsItsSubjectAsWritten() {
        XCTAssertEqual(ReadingPaneModel.ownSubject("Re: Pickup on Saturday?", title: title), "Re: Pickup on Saturday?")
    }

    func testAnEmptySubjectIsNotShown() {
        XCTAssertNil(ReadingPaneModel.ownSubject("  ", title: title))
        XCTAssertNil(ReadingPaneModel.ownSubject("Re:", title: title))
    }

    func testAWordThatStartsLikeAPrefixIsKept() {
        XCTAssertEqual(ReadingPaneModel.ownSubject("Reunion dinner", title: "Reunion"), "Reunion dinner")
        XCTAssertNil(ReadingPaneModel.ownSubject("Reunion", title: "Re: Reunion"))
    }
}
