import XCTest
import AppKit
import WebKit
@testable import FarnsworthUI

/// GRE-551: the Quote button, the user's own blockquote, from the editor to what is sent and how this
/// app's reading pane shows it.
@MainActor
final class BlockQuoteTests: XCTestCase {
    private func textView(_ text: NSAttributedString, select range: NSRange) -> QuoteTextView {
        let tv = QuoteTextView(usingTextLayoutManager: false)
        tv.isRichText = true
        tv.isEditable = true
        tv.textStorage?.setAttributedString(text)
        tv.setSelectedRange(range)
        return tv
    }
    private func textView(_ text: String, select range: NSRange) -> QuoteTextView {
        textView(NSAttributedString(string: text, attributes: [.font: NSFont.systemFont(ofSize: 13)]), select: range)
    }
    private func html(_ tv: NSTextView) -> String { RichTextHTML.html(from: tv.textStorage!) }

    func testQuoteWrapsTheSelectedParagraphsAndASecondPressUnwraps() {
        let tv = textView("Hi\nquoted one\nquoted two\nBye", select: NSRange(location: 5, length: 12))
        tv.toggleBlockQuote()
        XCTAssertEqual(html(tv), "<div>Hi</div>" + BlockQuote.open + "<div>quoted one</div><div>quoted two</div></blockquote><div>Bye</div>")
        XCTAssertFalse(html(tv).contains("gmail_quote"), "never Gmail's class, which readers fold away")
        let style = tv.textStorage!.attribute(.paragraphStyle, at: 5, effectiveRange: nil) as? NSParagraphStyle
        XCTAssertEqual(style?.headIndent, BlockQuote.editorInset, "set in beside its bar")
        tv.toggleBlockQuote()
        XCTAssertEqual(html(tv), "<div>Hi</div><div>quoted one</div><div>quoted two</div><div>Bye</div>")
        XCTAssertEqual((tv.textStorage!.attribute(.paragraphStyle, at: 5, effectiveRange: nil) as? NSParagraphStyle)?.headIndent, 0)
    }

    /// A blank line inside a quoted run stays inside it (chain review, 2026-11-03): it was sent as two
    /// blockquotes with an unbarred gap, while the editor drew one bar.
    func testABlankLineInsideAQuoteKeepsItOneQuote() {
        let tv = textView("Hi\nq1\n\nq2\nBye", select: NSRange(location: 3, length: 6))
        tv.toggleBlockQuote()
        XCTAssertEqual(html(tv), "<div>Hi</div>" + BlockQuote.open + "<div>q1</div><div><br></div><div>q2</div></blockquote><div>Bye</div>")
        XCTAssertEqual(RichTextHTML.plainText(from: tv.textStorage!), "Hi\n> q1\n>\n> q2\nBye")
    }

    /// A mixed selection quotes all of it rather than flipping each paragraph.
    func testAMixedSelectionQuotesEveryParagraph() {
        let tv = textView("a\nb", select: NSRange(location: 0, length: 0))
        tv.toggleBlockQuote()
        tv.setSelectedRange(NSRange(location: 0, length: 3))
        tv.toggleBlockQuote()
        XCTAssertEqual(html(tv), BlockQuote.open + "<div>a</div><div>b</div></blockquote>")
    }

    func testAnIndentInsideAQuoteKeepsBoth() {
        let tv = textView("a", select: NSRange(location: 0, length: 0))
        tv.toggleBlockQuote()
        tv.indent(by: 1)
        let style = tv.textStorage!.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle
        XCTAssertEqual(style?.headIndent, ParagraphIndent.editorStep + BlockQuote.editorInset)
        XCTAssertEqual(html(tv), BlockQuote.open + "<div style=\"margin-left:40px\">a</div></blockquote>")
    }

    /// The reply's quoted original is already a quote, and a list keeps its own indent.
    func testTheRepliesQuoteAndAListAreLeftAlone() {
        let reply = NSMutableAttributedString(string: "mine\n", attributes: [.font: NSFont.systemFont(ofSize: 13)])
        reply.append(ComposeModel.quote(sender: "A <a@x.com>", date: nil, plain: "old"))
        let tv = textView(reply, select: NSRange(location: 0, length: reply.length))
        tv.toggleBlockQuote()
        let sent = html(tv)
        XCTAssertTrue(sent.hasPrefix(BlockQuote.open + "<div>mine</div></blockquote>"), sent)
        XCTAssertEqual(sent.components(separatedBy: "data-fw-quote").count, 2, "only the user's line: \(sent)")
        XCTAssertTrue(sent.contains("gmail_quote"), "the original is still Gmail's quote")
        let quoteStart = RichTextHTML.quoteStart(in: tv.textStorage!)!
        XCTAssertFalse(BlockQuote.isQuoted(tv.textStorage!, at: quoteStart))

        let list = textView("x", select: NSRange(location: 0, length: 1))
        list.textStorage!.addAttribute(.fwListKind, value: "ul", range: NSRange(location: 0, length: 1))
        list.toggleBlockQuote()
        XCTAssertFalse(BlockQuote.isQuoted(list.textStorage!, at: 0))
    }

    /// The quote closes before a list opens, and the list before the quote, so the tags nest.
    func testAQuoteBesideAListNestsCleanly() {
        let tv = textView("q\nitem\nq2", select: NSRange(location: 0, length: 0))
        tv.toggleBlockQuote()
        tv.textStorage!.addAttribute(.fwListKind, value: "ul", range: NSRange(location: 2, length: 4))
        tv.setSelectedRange(NSRange(location: 8, length: 0))
        tv.toggleBlockQuote()
        XCTAssertEqual(html(tv), BlockQuote.open + "<div>q</div></blockquote><ul><li>item</li></ul>"
                       + BlockQuote.open + "<div>q2</div></blockquote>")
    }

    func testThePlainPartQuotesWithAMarker() {
        let tv = textView("Hi\nquoted\nBye", select: NSRange(location: 4, length: 0))
        tv.toggleBlockQuote()
        XCTAssertEqual(RichTextHTML.plainText(from: tv.textStorage!), "Hi\n> quoted\nBye")
    }

    /// Typing on an empty last line after pressing Quote types quoted.
    func testQuoteOnAnEmptyLineQuotesWhatIsTypedNext() {
        let tv = textView("Hi\n", select: NSRange(location: 3, length: 0))
        tv.toggleBlockQuote()
        tv.insertText("quoted", replacementRange: tv.selectedRange())
        XCTAssertEqual(html(tv), "<div>Hi</div>" + BlockQuote.open + "<div>quoted</div></blockquote>")
    }

    /// This app's reading pane folds a final blockquote as quoted history; not one the sender made on
    /// purpose with the Quote button. A plain final blockquote still folds.
    func testTheReadingPaneLeavesTheSendersOwnQuoteOpen() async throws {
        let own = "<div>As you said:</div>" + BlockQuote.open + "<div>ship it</div></blockquote>"
        let ownFolds = try await folds(own)
        XCTAssertEqual(ownFolds, false)
        let plain = "<div>As you said:</div><blockquote><div>ship it</div></blockquote>"
        let plainFolds = try await folds(plain)
        XCTAssertEqual(plainFolds, true)
    }

    private final class Box: NSObject, WKScriptMessageHandler {
        var quote: Bool?
        func userContentController(_ u: WKUserContentController, didReceive m: WKScriptMessage) {
            if m.name == EmailQuoteFold.messageName { quote = m.body as? Bool }
        }
    }

    private func folds(_ body: String) async throws -> Bool? {
        let box = Box()
        let config = EmailWebView.makeConfiguration(handler: box, folds: true)
        let web = WKWebView(frame: NSRect(x: 0, y: 0, width: 500, height: 400), configuration: config)
        web.loadHTMLString(EmailSanitizer.document(fromEmailHTML: body, imagePolicy: .embeddedOnly), baseURL: nil)
        for _ in 0..<300 where box.quote == nil { try await Task.sleep(for: .milliseconds(20)) }
        withExtendedLifetime(web) {}
        return box.quote
    }
}
