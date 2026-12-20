import XCTest
import AppKit
import MailStore
@testable import FarnsworthUI

@MainActor
final class QuoteFoldTests: XCTestCase {
    private func reply() -> NSAttributedString {
        let body = NSMutableAttributedString(string: "typed")
        body.append(ComposeModel.quote(sender: "Ada", date: nil, plain: "one\ntwo"))
        return body
    }

    func testFoldedSelectAllDeleteKeepsTheQuote() {
        let body = reply()
        let all = NSRange(location: 0, length: body.length)
        XCTAssertFalse(QuoteDisplay.allowsEdit(all, in: body, folded: true))
        let clamped = QuoteDisplay.clampSelection(all, in: body, folded: true)
        // To the end of the visible text: the newline before the hidden attribution stays (review C1).
        XCTAssertEqual(clamped, NSRange(location: 0, length: QuoteDisplay.visibleEnd(in: body)!))
        XCTAssertTrue(QuoteDisplay.allowsEdit(clamped, in: body, folded: true))
    }

    func testTypingAtTheEndOfVisibleTextWhileFoldedStaysOutOfTheQuote() {
        let body = reply()
        // The visible end is the newline before the hidden attribution (review C1: the quote's first
        // character was reachable, and typing there went into the attribution). The behaviour itself is
        // driven through a real editor in `QuoteReviewFixTests`.
        let end = QuoteDisplay.visibleEnd(in: body)!
        XCTAssertEqual(end, QuoteDisplay.quoteRange(in: body)!.location - 1)
        XCTAssertTrue(QuoteDisplay.allowsEdit(NSRange(location: end, length: 0), in: body, folded: true))
        XCTAssertFalse(QuoteDisplay.allowsEdit(NSRange(location: end, length: 1), in: body, folded: true))
        XCTAssertFalse(QuoteDisplay.allowsEdit(NSRange(location: end + 1, length: 0), in: body, folded: true))
    }

    func testUnfoldedEverythingIsEditable() {
        let body = reply()
        XCTAssertTrue(QuoteDisplay.allowsEdit(NSRange(location: 0, length: body.length), in: body, folded: false))
        XCTAssertEqual(QuoteDisplay.clampSelection(NSRange(location: body.length, length: 0), in: body, folded: false),
                       NSRange(location: body.length, length: 0))
    }

    func testFoldingHidesTheWholeQuoteAndUnfoldingShowsIt() {
        let tv = QuoteTextView(usingTextLayoutManager: false)
        let body = reply()
        tv.textStorage?.setAttributedString(body)
        let fold = QuoteFold(folded: true)
        let delegate = QuoteGlyphHider(fold: fold)
        tv.layoutManager?.delegate = delegate
        QuoteDisplay.apply(to: tv, palette: .dark, folded: true)
        tv.layoutManager?.ensureLayout(for: tv.textContainer!)
        let q = QuoteDisplay.quoteRange(in: body)!
        let glyph = tv.layoutManager!.glyphIndexForCharacter(at: q.location + 3)
        XCTAssertEqual(tv.layoutManager!.propertyForGlyph(at: glyph), .null, "a folded quote was drawn")

        fold.folded = false
        QuoteDisplay.apply(to: tv, palette: .dark, folded: false)
        tv.layoutManager?.ensureLayout(for: tv.textContainer!)
        let shown = tv.layoutManager!.glyphIndexForCharacter(at: q.location + 3)
        XCTAssertNotEqual(tv.layoutManager!.propertyForGlyph(at: shown), .null)
        XCTAssertEqual(tv.string, body.string, "folding changed the text")
    }

    func testRepliesStartFoldedAndForwardsDoNot() async throws {
        let store = try MailStore()
        try await store.upsertThreads([Thread(id: "t1")])
        try await store.upsertMessages([Message(id: "m1", threadId: "t1", sender: "a@x.com", subject: "S")])
        let r = await ComposeModel(intent: .reply(parentID: "m1"), store: store, composing: ComposeModelTests.FakeComposing())
        let f = await ComposeModel(intent: .forward(parentID: "m1"), store: store, composing: ComposeModelTests.FakeComposing())
        let n = await ComposeModel(intent: .new(to: ""), store: store, composing: ComposeModelTests.FakeComposing())
        XCTAssertTrue(r.quoteStartsFolded)
        XCTAssertFalse(f.quoteStartsFolded)
        XCTAssertFalse(n.quoteStartsFolded)
    }
}
