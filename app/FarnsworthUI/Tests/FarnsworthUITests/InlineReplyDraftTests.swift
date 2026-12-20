import XCTest
@testable import FarnsworthUI

/// Option B of app/inline-reply-drafts-options.md (prepared for the founder's decision, 2026-10-02): a
/// reopened draft's quote starts at an attribution whose NEXT non-blank line is quoted; unquoted lines
/// after that are inline answers inside the quote, as in the live editor.
@MainActor
final class InlineReplyDraftTests: XCTestCase {
    private let attribution = "On Sep 1, 2026, Jane <jane@x.com> wrote:"

    func testAQuoteWithInlineAnswersIsFound() {
        let plain = "top\n\n\(attribution)\n> a\nmy comment here\n> b"
        let at = (plain as NSString).range(of: attribution).location
        XCTAssertEqual(ComposeModel.quoteBoundary(in: plain), at)
    }

    func testAPlainQuoteIsStillFound() {
        let plain = "top\n\n\(attribution)\n> a\n> b"
        XCTAssertEqual(ComposeModel.quoteBoundary(in: plain), (plain as NSString).range(of: attribution).location)
    }

    func testBlankLinesBetweenTheAttributionAndTheQuoteAreAllowed() {
        let plain = "top\n\n\(attribution)\n\n> a"
        XCTAssertNotNil(ComposeModel.quoteBoundary(in: plain))
    }

    /// The user's own words that merely contain "On … wrote:" are not a quote unless a quoted line follows.
    func testAnAttributionNotFollowedByAQuotedLineIsNotAQuote() {
        XCTAssertNil(ComposeModel.quoteBoundary(in: "\(attribution)\nhello\n> a"))
        XCTAssertNil(ComposeModel.quoteBoundary(in: "\(attribution)"))
        XCTAssertNil(ComposeModel.quoteBoundary(in: "a reply with its quote deleted"))
    }
}
