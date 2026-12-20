import XCTest
import AppKit
import SwiftUI
import MailStore
@testable import FarnsworthUI

/// The final review of the quote slice (2026-09-30), driven through a REAL editor: the earlier tests
/// checked helpers, and the text view's own behaviour (typing attributes, end-of-document, its list
/// commands) is where the defects were.
@MainActor
final class QuoteReviewFixTests: XCTestCase {
    @Observable @MainActor final class Holder {
        var text: NSAttributedString
        init(_ text: NSAttributedString) { self.text = text }
    }

    private struct Host: View {
        @Bindable var holder: Holder
        let fold: QuoteFold
        let controller: RichTextEditingController
        var body: some View {
            RichTextEditor(text: $holder.text, controller: controller, quoteFold: fold)
                .frame(width: 400, height: 300)
                .environment(\.palette, .dark)
        }
    }

    private struct Editor {
        let tv: NSTextView
        let holder: Holder
        let fold: QuoteFold
        let controller: RichTextEditingController
        let window: NSWindow
    }

    private func textView(in view: NSView) -> NSTextView? {
        if let tv = view as? NSTextView { return tv }
        for sub in view.subviews { if let tv = textView(in: sub) { return tv } }
        return nil
    }

    private func pump() { RunLoop.main.run(until: Date().addingTimeInterval(0.1)) }

    private func reply(typed: String = "", quoted: String = "one\ntwo") -> NSAttributedString {
        let body = NSMutableAttributedString(string: typed)
        body.append(ComposeModel.quote(sender: "Ada", date: nil, plain: quoted))
        return body
    }

    private func editor(_ text: NSAttributedString, folded: Bool) throws -> Editor {
        let holder = Holder(text)
        let fold = QuoteFold(folded: folded)
        let controller = RichTextEditingController()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = NSHostingView(rootView: Host(holder: holder, fold: fold, controller: controller))
        pump()
        let tv = try XCTUnwrap(textView(in: window.contentView!))
        window.makeFirstResponder(tv)
        return Editor(tv: tv, holder: holder, fold: fold, controller: controller, window: window)
    }

    private func attributionIntact(_ s: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(s.contains("\nOn a previous message, Ada wrote:\n> one"), "attribution damaged: \(s.debugDescription)",
                      file: file, line: line)
        XCTAssertNotNil(ComposeModel.quoteBoundary(in: s), "the quote can no longer be found", file: file, line: line)
    }

    // MARK: C1: the end of the visible text while folded

    func testTypingAtTheEndOfAFoldedReplyStaysOutOfTheQuote() throws {
        let e = try editor(reply(), folded: true)
        e.tv.moveToEndOfDocument(nil)
        e.tv.insertText("Thanks", replacementRange: e.tv.selectedRange())
        pump()
        // The visible end of a reply with nothing typed is the blank line above the hidden attribution.
        XCTAssertTrue(e.tv.string.hasPrefix("\nThanks\nOn a previous message"), e.tv.string.debugDescription)
        attributionIntact(e.tv.string)
        let html = RichTextHTML.html(from: e.holder.text)
        XCTAssertFalse(html.contains("ThanksOn"), html)
        XCTAssertTrue(html.contains(RichTextHTML.gmailAttrOpen + "On a previous message, Ada wrote:"), html)
    }

    func testReturnAtTheEndOfAFoldedReplyMakesAVisibleLine() throws {
        let e = try editor(reply(typed: "Hi"), folded: true)
        e.tv.moveToEndOfDocument(nil)
        let before = e.tv.selectedRange().location
        e.tv.insertNewline(nil)
        pump()
        XCTAssertEqual(e.tv.selectedRange().location, before + 1, "Return did nothing visible")
        attributionIntact(e.tv.string)
    }

    func testFoldedSelectAllDeleteThenTypingKeepsTheAttribution() throws {
        let e = try editor(reply(typed: "Hello there"), folded: true)
        e.tv.selectAll(nil)
        e.tv.deleteBackward(nil)
        e.tv.insertText("Hi", replacementRange: e.tv.selectedRange())
        pump()
        XCTAssertTrue(e.tv.string.hasPrefix("Hi"), e.tv.string.debugDescription)
        XCTAssertFalse(e.tv.string.contains("Hello there"))
        attributionIntact(e.tv.string)
    }

    func testAListCommandAtTheEndOfAFoldedReplyLeavesTheQuoteAlone() throws {
        let e = try editor(reply(typed: "Hi"), folded: true)
        e.tv.moveToEndOfDocument(nil)
        e.controller.toggleList(ordered: false)
        pump()
        attributionIntact(e.tv.string)
        XCTAssertFalse(e.tv.string.contains("\tOn a previous"), e.tv.string.debugDescription)
    }

    // MARK: M2: folding with the caret inside the quote

    func testFoldingMovesACaretOutOfTheQuote() throws {
        let e = try editor(reply(typed: "Hi"), folded: false)
        let inside = (e.tv.string as NSString).range(of: "> two").location + 3
        e.tv.setSelectedRange(NSRange(location: inside, length: 0))
        e.fold.folded = true
        pump()
        let q = try XCTUnwrap(QuoteDisplay.quoteRange(in: e.tv.textStorage!))
        XCTAssertLessThan(e.tv.selectedRange().location, q.location, "the caret was left inside the hidden quote")
    }

    // MARK: I3: a click at a quoted line's start

    func testAClickAtAQuotedLinesStartLandsAfterItsMarker() {
        let body = reply(quoted: "one\ntwo\nthree")
        let markers = QuoteDisplay.markerRanges(in: body)
        let second = markers[1]
        let end = NSRange(location: body.length, length: 0)
        let clicked = QuoteDisplay.skipMarkers(NSRange(location: second.location, length: 0), from: end, in: body)
        XCTAssertEqual(clicked.location, second.location + second.length, "a click jumped to the line above")
        let upArrow = QuoteDisplay.skipMarkers(NSRange(location: second.location, length: 0),
                                               from: NSRange(location: markers[2].location, length: 0), in: body)
        XCTAssertEqual(upArrow.location, second.location + second.length)
    }

    // MARK: I2: wrapped quoted paragraphs

    func testTheBarAndIndentCoverEveryLineOfAWrappedQuotedParagraph() throws {
        let long = String(repeating: "word ", count: 120)
        let e = try editor(reply(typed: "Hi", quoted: long), folded: false)
        let tv = try XCTUnwrap(e.tv as? QuoteTextView)
        let quoted = (tv.string as NSString).range(of: "> word")
        XCTAssertTrue(QuoteDisplay.barRanges(in: tv.textStorage!).contains { NSLocationInRange(quoted.location + 300, $0) },
                      "the bar stops at the quoted paragraph's first line")
        let style = tv.textStorage?.attribute(.paragraphStyle, at: quoted.location + 300, effectiveRange: nil) as? NSParagraphStyle
        XCTAssertGreaterThan(style?.headIndent ?? 0, 0, "a wrapped quoted line starts at the margin")
        XCTAssertEqual(style?.firstLineHeadIndent ?? -1, 0, "the first line is indented by its own hidden marker")
    }

    // MARK: I1: typing above a long quote

    func testTypingAboveTheQuoteDoesNotRedrawTheWholeQuote() throws {
        let lines = (1...3000).map { "line \($0)" }.joined(separator: "\n")
        let e = try editor(reply(typed: "Hi", quoted: lines), folded: false)
        e.tv.setSelectedRange(NSRange(location: 2, length: 0))
        let before = QuoteDisplay.fullPasses
        for c in ["a", "b", "c", "d", "e"] {
            e.tv.insertText(c, replacementRange: e.tv.selectedRange())
        }
        pump()
        XCTAssertEqual(QuoteDisplay.fullPasses, before, "every keystroke above the quote redrew all of it")
        XCTAssertTrue(e.tv.string.hasPrefix("Hiabcde"))
        // Skipping the redraw is only right if the look moved with the text: the markers stay hidden.
        let first = QuoteDisplay.markerRanges(in: e.tv.textStorage!)[0]
        let color = e.tv.layoutManager?.temporaryAttribute(.foregroundColor, atCharacterIndex: first.location,
                                                            effectiveRange: nil) as? NSColor
        XCTAssertEqual(color, .clear, "typing above the quote left its markers visible")
        let last = QuoteDisplay.markerRanges(in: e.tv.textStorage!).last!
        let lastColor = e.tv.layoutManager?.temporaryAttribute(.foregroundColor, atCharacterIndex: last.location,
                                                                effectiveRange: nil) as? NSColor
        XCTAssertEqual(lastColor, .clear)
    }

    func testAFoldChangeRedrawsTheQuote() throws {
        let e = try editor(reply(), folded: false)
        let before = QuoteDisplay.fullPasses
        e.fold.folded = true
        pump()
        XCTAssertGreaterThan(QuoteDisplay.fullPasses, before)
    }

    // MARK: I4: inline replies stay visible

    func testAQuoteWithInlineRepliesIsNotFoldedAway() {
        let body = NSMutableAttributedString(attributedString: ComposeModel.quote(sender: "Ada", date: nil, plain: "q1\nq2"))
        let afterQ1 = (body.string as NSString).range(of: "> q1").upperBound
        body.insert(NSAttributedString(string: "\nmy answer", attributes: [.fwQuote: true]), at: afterQ1)
        let html = "<div>See inline.</div>" + RichTextHTML.html(from: body)
        XCTAssertFalse(html.contains("gmail_quote"), "Gmail and Farnsworth would fold the answers away")
        XCTAssertTrue(html.contains("my answer"))
        XCTAssertTrue(html.contains("border-left"), "the quoted lines lost their bar")
    }

    func testAQuoteWithoutInlineRepliesStillFolds() {
        let html = "<div>Thanks</div>" + RichTextHTML.html(from: ComposeModel.quote(sender: "Ada", date: nil, plain: "q"))
        XCTAssertTrue(html.contains("gmail_quote"))
    }

    // MARK: M5: a reopened forward draft is not folded

    func testAReopenedForwardDraftOpensUnfolded() async throws {
        let store = try MailStore()
        try await store.upsertThreads([Thread(id: "t1")])
        try await store.upsertMessages([Message(id: "d1", threadId: "t1", sender: "me@x.com", subject: "Fwd: Plans",
                                                internalDate: Date(timeIntervalSince1970: 0))])
        try await store.setBody(MessageBody(messageId: "d1", html: nil, plain: "fyi"), messageID: "d1")
        let model = await ComposeModel(intent: .editDraft(messageID: "d1"), store: store,
                                       composing: ComposeModelTests.FakeComposing())
        XCTAssertFalse(model.quoteStartsFolded)
    }
}

// MARK: - The deferred minors (founder, 2026-10-02: "work on the deferred minors")

extension QuoteReviewFixTests {
    /// M1: Undo of an edit inside the quote, after folding, unfolds and goes through.
    func testUndoIntoAFoldedQuoteUnfoldsAndUndoes() throws {
        let e = try editor(reply(typed: "Hi"), folded: false)
        let one = (e.tv.string as NSString).range(of: "> one")
        e.tv.setSelectedRange(NSRange(location: one.location + one.length, length: 0))
        e.tv.insertText("X", replacementRange: e.tv.selectedRange())
        e.tv.breakUndoCoalescing()
        pump()
        XCTAssertTrue(e.tv.string.contains("> oneX"))
        e.fold.folded = true
        pump()
        e.tv.undoManager?.undo()
        pump()
        XCTAssertFalse(e.tv.string.contains("> oneX"), "Undo did nothing")
        XCTAssertFalse(e.fold.folded, "the quote stayed folded over the change Undo made")
    }

    /// M3: Return in the middle of a quoted line splits the quote around a new, unquoted line.
    func testReturnMidQuotedLineSplitsTheQuote() throws {
        let e = try editor(reply(typed: "Hi"), folded: false)
        let one = (e.tv.string as NSString).range(of: "> one")
        e.tv.setSelectedRange(NSRange(location: one.location + 3, length: 0))   // "> o|ne"
        e.tv.insertNewline(nil)
        e.tv.insertText("ans", replacementRange: e.tv.selectedRange())
        pump()
        XCTAssertTrue(e.tv.string.contains("> o\nans\n> ne"), e.tv.string.debugDescription)
    }

    func testReturnAtTheEndOfAQuotedLineStillContinuesTheQuote() throws {
        let e = try editor(reply(typed: "Hi"), folded: false)
        let one = (e.tv.string as NSString).range(of: "> one")
        e.tv.setSelectedRange(NSRange(location: one.location + one.length, length: 0))
        e.tv.insertNewline(nil)
        e.tv.insertText("more", replacementRange: e.tv.selectedRange())
        pump()
        XCTAssertTrue(e.tv.string.contains("> one\n> more"), e.tv.string.debugDescription)
    }

    /// M4: the first Backspace at a quoted line's start takes the line out of the quote; the second
    /// joins it to the line above.
    func testBackspaceAtAQuotedLinesStartUnquotesItThenJoins() throws {
        let e = try editor(reply(typed: "Hi"), folded: false)
        let two = (e.tv.string as NSString).range(of: "> two")
        e.tv.setSelectedRange(NSRange(location: two.location + 2, length: 0))   // just after the marker
        e.tv.deleteBackward(nil)
        pump()
        XCTAssertTrue(e.tv.string.contains("> one\ntwo"), e.tv.string.debugDescription)
        e.tv.deleteBackward(nil)
        pump()
        XCTAssertTrue(e.tv.string.contains("> onetwo"), e.tv.string.debugDescription)
    }

    /// M6: the "•••" control says what it does to VoiceOver.
    func testTheFoldControlHasAnAccessibleName() {
        XCTAssertEqual(QuoteDisplay.foldControlLabel(folded: true), "Show Quoted Text")
        XCTAssertEqual(QuoteDisplay.foldControlLabel(folded: false), "Hide Quoted Text")
    }

    /// M7: several lines pasted into a quoted line stay quoted, and so does the rest of that line.
    func testAMultiLinePasteIntoAQuotedLineStaysQuoted() throws {
        let e = try editor(reply(typed: "Hi", quoted: "hello"), folded: false)
        let hello = (e.tv.string as NSString).range(of: "> hello")
        e.tv.setSelectedRange(NSRange(location: hello.location + 5, length: 0))   // "> hel|lo"
        let board = NSPasteboard(name: NSPasteboard.Name("farnsworth-test-\(UUID().uuidString)"))
        board.clearContents()
        board.setString("x\ny", forType: .string)
        XCTAssertTrue(e.tv.readSelection(from: board, type: .string))
        pump()
        XCTAssertTrue(e.tv.string.contains("> helx\n> ylo"), e.tv.string.debugDescription)
    }

    func testPastingIntoTheUsersOwnTextIsUnchanged() throws {
        let e = try editor(reply(typed: "Hi"), folded: false)
        e.tv.setSelectedRange(NSRange(location: 2, length: 0))
        let board = NSPasteboard(name: NSPasteboard.Name("farnsworth-test-\(UUID().uuidString)"))
        board.clearContents()
        board.setString("x\ny", forType: .string)
        _ = e.tv.readSelection(from: board, type: .string)
        pump()
        XCTAssertTrue(e.tv.string.hasPrefix("Hix\ny"), e.tv.string.debugDescription)
    }

    /// M8: only a line that reads as an attribution is sent as one.
    func testALineThatIsNotAnAttributionIsNotSentAsOne() {
        let body = NSMutableAttributedString(string: "Hi\n\n")
        body.append(NSAttributedString(string: "Some text\n> one", attributes: [.fwQuote: true]))
        let html = RichTextHTML.html(from: body)
        XCTAssertFalse(html.contains("gmail_attr\">Some text"), html)
        XCTAssertTrue(html.contains("<div>Some text</div>"), html)
        XCTAssertTrue(html.contains("<div>one</div>"), html)
    }

    func testARealAttributionIsStillSentAsOne() {
        let html = RichTextHTML.html(from: reply(typed: "Hi"))
        XCTAssertTrue(html.contains(RichTextHTML.gmailAttrOpen + "On a previous message, Ada wrote:<br></div>"), html)
    }
}

// MARK: - Second review (2026-10-02): paste types and nested quotes

extension QuoteReviewFixTests {
    /// Files pasted into a quoted line are not turned into quoted file names (the pasteboard also
    /// carries their names as text; only a TEXT paste is quoted).
    func testPastingFilesIntoAQuotedLineIsNotQuotedText() throws {
        let e = try editor(reply(typed: "Hi", quoted: "hello"), folded: false)
        let hello = (e.tv.string as NSString).range(of: "> hello")
        e.tv.setSelectedRange(NSRange(location: hello.location + 5, length: 0))
        let board = NSPasteboard(name: NSPasteboard.Name("farnsworth-test-\(UUID().uuidString)"))
        board.declareTypes([.fileURL, .string], owner: nil)
        board.setString("file:///tmp/a.txt", forType: .fileURL)
        board.setString("a.txt\nb.txt", forType: .string)
        _ = e.tv.readSelection(from: board, type: .fileURL)
        pump()
        XCTAssertFalse(e.tv.string.contains("> b.txt"), e.tv.string.debugDescription)
    }

    /// Splitting, continuing and pasting inside a NESTED quoted line keep its level.
    func testANestedQuotedLineKeepsItsLevel() throws {
        let e = try editor(reply(typed: "Hi", quoted: "> older"), folded: false)
        let line = (e.tv.string as NSString).range(of: "> > older")
        e.tv.setSelectedRange(NSRange(location: line.location + 6, length: 0))   // "> > ol|der"
        e.tv.insertNewline(nil)
        pump()
        XCTAssertTrue(e.tv.string.contains("> > ol\n\n> > der"), e.tv.string.debugDescription)
        let tail = (e.tv.string as NSString).range(of: "> > der")
        e.tv.setSelectedRange(NSRange(location: tail.location + tail.length, length: 0))
        e.tv.insertNewline(nil)
        e.tv.insertText("x", replacementRange: e.tv.selectedRange())
        pump()
        XCTAssertTrue(e.tv.string.contains("> > der\n> > x"), e.tv.string.debugDescription)
    }

    func testAPasteIntoANestedQuotedLineKeepsItsLevel() {
        let body = reply(typed: "Hi", quoted: "> older")
        let line = (body.string as NSString).range(of: "> > older")
        XCTAssertEqual(QuoteDisplay.quotedPaste("a\nb", at: NSRange(location: line.location + 6, length: 0), in: body),
                       "a\n> > b")
    }
}
