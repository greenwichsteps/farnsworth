import XCTest
import AppKit
@testable import FarnsworthUI

/// The quote is sent as Gmail's quote (app/compose-quote-design.md §3).
@MainActor
final class QuoteHTMLTests: XCTestCase {
    private let blockquoteOpen = "<blockquote class=\"gmail_quote\" style=\"margin:0px 0px 0px 0.8ex;border-left:1px solid rgb(204,204,204);padding-left:1ex\">"

    private func reply(typed: String, quoted: String) -> NSAttributedString {
        let body = NSMutableAttributedString(string: typed)
        body.append(ComposeModel.quote(sender: "Ada <ada@x.com>", date: nil, plain: quoted))
        return body
    }

    func testTheQuoteIsWrittenAsGmailsQuote() {
        let html = RichTextHTML.html(from: ComposeModel.quote(sender: "Ada", date: nil, plain: "one\ntwo"))
        XCTAssertEqual(html, "<div><br></div><div><br></div>"
            // Current Gmail's outer class (founder, live 2026-09-30: Gmail web did not fold the older form).
            + "<div class=\"gmail_quote gmail_quote_container\"><div dir=\"ltr\" class=\"gmail_attr\">On a previous message, Ada wrote:<br></div>"
            + blockquoteOpen + "<div>one</div><div>two</div></blockquote></div>")
    }

    func testTheWrapperFollowsTheTypedTextInOnePiece() {
        let html = RichTextHTML.html(from: reply(typed: "Sounds good", quoted: "hello"))
        XCTAssertTrue(html.hasPrefix("<div>Sounds good</div>"), html)
        XCTAssertTrue(html.contains(RichTextHTML.gmailQuoteOpen))
        XCTAssertTrue(html.hasSuffix("<div>hello</div></blockquote></div>"), html)
        XCTAssertFalse(html.contains("<div>&gt; "), "a quoted line kept its marker")
    }

    func testAnEmptyQuotedLineIsABreakInsideTheBlockquote() {
        let html = RichTextHTML.html(from: ComposeModel.quote(sender: "Ada", date: nil, plain: "one\n\ntwo"))
        XCTAssertTrue(html.contains(blockquoteOpen + "<div>one</div><div><br></div><div>two</div></blockquote>"), html)
    }

    /// The user's own words typed between quoted lines are theirs, not the quote's.
    func testAnInlineReplyClosesAndReopensTheBlockquote() {
        let body = NSMutableAttributedString(attributedString: ComposeModel.quote(sender: "Ada", date: nil, plain: "q1\nq2"))
        let ns = body.string as NSString
        let afterQ1 = ns.range(of: "> q1").upperBound
        body.insert(NSAttributedString(string: "\nmy answer", attributes: [.fwQuote: true]), at: afterQ1)
        let html = RichTextHTML.html(from: body)
        // Answered inline, the quote is not marked as Gmail's (review, 2026-09-30), or recipients' Gmail
        // and Farnsworth would fold the answers away; the quoted lines keep their bar inline.
        let open = RichTextHTML.inlineBlockquoteOpen
        XCTAssertTrue(html.contains(open + "<div>q1</div></blockquote><div>my answer</div>"
            + open + "<div>q2</div></blockquote></div>"), html)
        XCTAssertFalse(html.contains("gmail_quote"))
    }

    func testQuotedTextIsEscaped() {
        let html = RichTextHTML.html(from: ComposeModel.quote(sender: "Ada", date: nil, plain: "a <b> & c"))
        XCTAssertTrue(html.contains("<div>a &lt;b&gt; &amp; c</div>"), html)
    }

    /// A deeper level in the original's own text is a nested bar, as Gmail writes it (founder,
    /// 2026-11-03), never literal "> " text inside one bar.
    func testEachQuoteLevelIsItsOwnNestedBar() {
        let html = RichTextHTML.html(from: ComposeModel.quote(sender: "Ada", date: nil, plain: "newer\n> older\n>> oldest\nnewer again"))
        let bar = RichTextHTML.blockquoteOpen
        XCTAssertTrue(html.contains("\(bar)<div>newer</div>\(bar)<div>older</div>\(bar)<div>oldest</div></blockquote></blockquote><div>newer again</div></blockquote>"), html)
        XCTAssertFalse(html.contains("&gt;"), "no marker is sent as text")
    }

    func testQuoteDepthReadsEverySpelling() {
        XCTAssertEqual(RichTextHTML.quoteDepth("> > a").depth, 2)
        XCTAssertEqual(RichTextHTML.quoteDepth(">> a").depth, 2)
        XCTAssertEqual(RichTextHTML.quoteDepth("> > a").length, 4)
        XCTAssertEqual(RichTextHTML.quoteDepth("plain").depth, 0)
    }

    func testABodyWithNoQuoteIsUnchanged() {
        let body = NSAttributedString(string: "just text\nmore")
        XCTAssertEqual(RichTextHTML.html(from: body), "<div>just text</div><div>more</div>")
    }

    func testThePlainTextKeepsItsMarkers() {
        let q = ComposeModel.quote(sender: "Ada", date: nil, plain: "one")
        XCTAssertTrue(RichTextHTML.plainText(from: q).hasSuffix("> one"))
    }

    func testPrefixLengths() {
        XCTAssertEqual(RichTextHTML.quotePrefixLength("> hi"), 2)
        XCTAssertEqual(RichTextHTML.quotePrefixLength(">hi"), 1)
        XCTAssertEqual(RichTextHTML.quotePrefixLength(">"), 1)
        XCTAssertEqual(RichTextHTML.quotePrefixLength("hi"), 0)
    }
}
