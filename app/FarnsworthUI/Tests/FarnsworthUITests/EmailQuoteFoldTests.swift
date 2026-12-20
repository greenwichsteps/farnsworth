import XCTest
import WebKit
@testable import FarnsworthUI

/// The quote fold, run as production runs it: the sanitized document (with its CSP), the shared
/// non-persistent store, JS off, our script in the isolated world (GRE-275).
@MainActor
final class EmailQuoteFoldTests: XCTestCase {
    private final class Box: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
        var quote: Bool?
        var finished = false
        func userContentController(_ u: WKUserContentController, didReceive m: WKScriptMessage) {
            if m.name == EmailQuoteFold.messageName { quote = m.body as? Bool }
        }
        func webView(_ w: WKWebView, didFinish n: WKNavigation!) { finished = true }
    }

    /// Loads `body` as an email; returns the web view, whether a quote was reported, and the box.
    private func load(_ body: String) async throws -> (WKWebView, Bool, Box) {
        let box = Box()
        let config = WKWebViewConfiguration()
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        config.websiteDataStore = EmailWebStore.shared
        let world = WKContentWorld.world(name: EmailWebView.worldName)
        config.userContentController.addUserScript(
            WKUserScript(source: EmailQuoteFold.script, injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: world))
        config.userContentController.add(box, contentWorld: world, name: EmailQuoteFold.messageName)
        let web = WKWebView(frame: NSRect(x: 0, y: 0, width: 500, height: 400), configuration: config)
        web.navigationDelegate = box
        web.loadHTMLString(EmailSanitizer.document(fromEmailHTML: body, imagePolicy: .embeddedOnly), baseURL: nil)
        for _ in 0..<300 where !(box.finished && box.quote != nil) { try await Task.sleep(for: .milliseconds(20)) }
        return (web, try XCTUnwrap(box.quote, "no quote message"), box)
    }

    private func eval(_ web: WKWebView, _ js: String) async throws -> Any? {
        try await web.evaluateJavaScript(js, in: nil, contentWorld: .world(name: EmailWebView.worldName))
    }

    private func visibleText(_ web: WKWebView) async throws -> String {
        (try await eval(web, "document.body.innerText") as? String) ?? ""
    }

    func testAGmailReplyFoldsFromItsQuote() async throws {
        let (web, quote, _) = try await load("<div>Thanks!</div><div class=\"gmail_quote\"><div class=\"gmail_attr\">On x, A wrote:</div><blockquote class=\"gmail_quote\">old text</blockquote></div><div>after</div>")
        XCTAssertTrue(quote)
        let text = try await visibleText(web)
        XCTAssertTrue(text.contains("Thanks!")); XCTAssertFalse(text.contains("old text")); XCTAssertFalse(text.contains("after"))
    }

    func testShowingAndHidingRestoresAndReturnsTheHeight() async throws {
        let (web, _, _) = try await load("<div>Hi</div><blockquote type=\"cite\">" + String(repeating: "<p>line</p>", count: 40) + "</blockquote>")
        let foldedValue = try await eval(web, EmailQuoteFold.setHidden(true))
        let folded = try XCTUnwrap(foldedValue as? Double)
        let shownValue = try await eval(web, EmailQuoteFold.setHidden(false))
        let shown = try XCTUnwrap(shownValue as? Double)
        XCTAssertGreaterThan(shown, folded + 100)
        let refoldedValue = try await eval(web, EmailQuoteFold.setHidden(true))
        let refolded = try XCTUnwrap(refoldedValue as? Double)
        XCTAssertEqual(refolded, folded, accuracy: 1)
    }

    /// Outlook's marker is an empty div; the quote is its FOLLOWING siblings (and an ancestor's).
    func testOutlookFoldsEverythingAfterItsMarker() async throws {
        let (web, quote, _) = try await load("<div><p>Reply</p><div id=\"appendonsend\"></div><hr><p>From: A</p><p>original</p></div><p>tail</p>")
        XCTAssertTrue(quote)
        let text = try await visibleText(web)
        XCTAssertTrue(text.contains("Reply")); XCTAssertFalse(text.contains("original")); XCTAssertFalse(text.contains("tail"))
    }

    func testTextThatMerelySaysGmailQuoteIsNotFolded() async throws {
        let (_, quote, _) = try await load("<p>The class is called gmail_quote, and type=\"cite\" too.</p><p>more</p>")
        XCTAssertFalse(quote)
    }

    func testAnInlineAnswerContainerIsNotFoldedButACommentMentioningItChangesNothing() async throws {
        let (_, inline, _) = try await load("<div>See inline.</div><div data-fw-inline=\"1\"><blockquote>q</blockquote><div>answer</div></div>")
        XCTAssertFalse(inline)
        let (_, gmail, _) = try await load("<div>Hi</div><!-- data-fw-inline --><div class=\"gmail_quote\">old</div>")
        XCTAssertTrue(gmail)
    }

    func testAMessageThatIsOnlyAQuoteIsNotFolded() async throws {
        let (_, quote, _) = try await load("<div class=\"gmail_quote\"><blockquote class=\"gmail_quote\">only this</blockquote></div>")
        XCTAssertFalse(quote, "an all-quote message would fold to nothing")
    }

    func testABlockquoteMidMessageIsNotFoldedButAFinalOneIs() async throws {
        let (_, mid, _) = try await load("<p>He said:</p><blockquote>a line</blockquote><p>and I agree.</p>")
        XCTAssertFalse(mid)
        let (_, last, _) = try await load("<p>Agreed.</p><blockquote>old</blockquote>")
        XCTAssertTrue(last)
    }

    func testSenderImportantCSSCannotUnfold() async throws {
        let (web, _, _) = try await load("<style>.gmail_quote, blockquote { display: block !important }</style><div>Hi</div><div class=\"gmail_quote\">hidden</div>")
        let text = try await visibleText(web)
        XCTAssertFalse(text.contains("hidden"))
    }

    /// Showing restores a node's own inline display value.
    func testShowingRestoresAnInlineDisplayValue() async throws {
        let (web, _, _) = try await load("<div>Hi</div><div class=\"gmail_quote\" style=\"display:flex\">q</div>")
        _ = try await eval(web, EmailQuoteFold.setHidden(false))
        let display = try await eval(web, "document.querySelector('.gmail_quote').style.display") as? String
        XCTAssertEqual(display, "flex")
    }

    // MARK: Final-review minors (2026-10-03)

    /// Minor 1: `Document` named properties shadow its methods in every world, so `<img name=...>` could
    /// make the script throw (no fold, no message) or read the image as `document.body`.
    func testASendersNamedImagesCannotBreakTheFold() async throws {
        for name in ["createRange", "body", "createElement", "querySelector"] {
            let (web, quote, _) = try await load("<img name=\"\(name)\"><div>Hi</div><div class=\"gmail_quote\">old</div>tail text")
            XCTAssertTrue(quote, "name=\(name) stopped the fold")
            let text = try await visibleText(web)
            XCTAssertFalse(text.contains("old"), "name=\(name)"); XCTAssertFalse(text.contains("tail"), "name=\(name)")
        }
    }

    /// Minor 2: a table that only WRAPS the quote is not content of its own.
    func testAQuoteOnlyMessageInsideATableIsNotFolded() async throws {
        let (_, quote, _) = try await load("<table><tr><td><div class=\"gmail_quote\">only the quote</div></td></tr></table>")
        XCTAssertFalse(quote, "it would fold to a blank message")
        let (_, real, _) = try await load("<table><tr><td>Hi there</td></tr></table><div class=\"gmail_quote\">old</div>")
        XCTAssertTrue(real, "text in a table is still content")
    }

    /// Minor 3: whitespace after the cut shows as blank lines where white space is preserved.
    func testNoBlankLinesAfterAFoldedQuoteInPreformattedText() async throws {
        let (web, quote, _) = try await load("<pre>Hi<div class=\"gmail_quote\">old</div>\n\n\n\n\n\n</pre>")
        XCTAssertTrue(quote)
        let text = try await visibleText(web)
        XCTAssertFalse(text.contains("\n\n\n"), "blank lines after the folded quote: \(text.debugDescription)")
        _ = try await eval(web, EmailQuoteFold.setHidden(false))
        let shown = try await visibleText(web)
        XCTAssertTrue(shown.contains("old\n\n\n"), "showing must restore the white space: \(shown.debugDescription)")
    }
}
