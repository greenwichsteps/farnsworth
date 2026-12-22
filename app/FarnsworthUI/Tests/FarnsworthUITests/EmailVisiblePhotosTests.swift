import XCTest
import SwiftUI
import WebKit
import MailStore
@testable import FarnsworthUI

/// GRE-553: the reading pane says which photos it drew, in a real email view hosted as production
/// hosts it, and a quote carries only those.
@MainActor
final class EmailVisiblePhotosTests: XCTestCase {
    @Observable @MainActor final class Holder {
        var html: String
        var shown = false
        var hasQuote: Bool?
        init(_ html: String) { self.html = html }
    }

    private struct Host: View {
        @Bindable var holder: Holder
        var body: some View {
            EmailMessageView(html: holder.html, imagePolicy: .embeddedOnly,
                             quoteShown: $holder.shown, onHasQuote: { holder.hasQuote = $0 })
                .frame(width: 500)
        }
    }

    private let photo = InlineImageBytes(mimeType: "image/png", data: TestImages.data(40, 30))

    private func webView(in view: NSView) -> PaneScrollingWebView? {
        if let w = view as? PaneScrollingWebView { return w }
        for sub in view.subviews { if let w = webView(in: sub) { return w } }
        return nil
    }

    private func wait(_ condition: () -> Bool, seconds: Double = 8) {
        let end = Date().addingTimeInterval(seconds)
        while !condition(), Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
    }

    /// Synchronous on purpose, as `EmailQuoteFoldViewTests`: an async test on the main actor starves the
    /// main-queue work WebKit needs.
    private func run(_ web: WKWebView, _ script: String) -> Any? {
        var out: Any??
        web.evaluateJavaScript(script, in: nil, in: .world(name: EmailWebView.worldName)) { out = try? $0.get() }
        wait { out != nil }
        return out ?? nil
    }

    /// The photos drawn in `raw`, rendered as the pane renders it, every Content-ID in `ids` stored.
    private let mark = InlineImageHTML.mark(accountId: "acct", messageId: "m1")

    private func drawn(_ raw: String, ids: [String] = ["a", "b"], checkedMark: String? = nil,
                       check: ((WKWebView) -> Void)? = nil) throws -> Set<String>? {
        var images: [String: InlineImageBytes] = [:]
        for id in ids { images[id] = photo }
        let holder = Holder(InlineImageHTML.rewrite(html: raw, images: images, mark: mark))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 900),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = NSHostingView(rootView: Host(holder: holder))
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        let web = try XCTUnwrap(webView(in: window.contentView!))
        wait { holder.hasQuote != nil }
        wait { (self.run(web, "document.readyState") as? String) == "complete" }
        // Until the answer has held still for half a second (up to 10 s), not a fixed 0.3 s.
        let script = EmailVisiblePhotos.script(mark: checkedMark ?? mark)
        var result = EmailVisiblePhotos.contentIDs(run(web, script)), stillSince = Date()
        let end = Date().addingTimeInterval(10)
        while Date() < end, Date().timeIntervalSince(stillSince) < 0.5 {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            let now = EmailVisiblePhotos.contentIDs(run(web, script))
            if now != result { result = now; stillSince = Date() }
        }
        check?(web)
        withExtendedLifetime(window) {}
        return result
    }

    func testAPhotoOnShowIsDrawn() throws {
        XCTAssertEqual(try drawn(#"<p>Hi</p><img src="cid:a"><p>Bye</p>"#), ["a"])
    }

    /// The fragment is the mark and the id percent-encoded, and the picture still loads with it on.
    func testAnOddIDRoundTrips() throws {
        XCTAssertEqual(try drawn(#"<img src="cid:a%20b/c">"#, ids: ["a b/c"]), ["a b/c"])
    }

    func testAHiddenAncestorHidesIt() throws {
        XCTAssertEqual(try drawn(#"<img src="cid:a"><div style="display:none"><img src="cid:b"></div>"#), ["a"])
        XCTAssertEqual(try drawn(#"<img src="cid:a"><div style="height:0;overflow:hidden"><img src="cid:b"></div>"#), ["a"])
        XCTAssertEqual(try drawn(#"<img src="cid:a"><div style="position:absolute;left:-9999px"><img src="cid:b"></div>"#), ["a"])
        XCTAssertEqual(try drawn(#"<img src="cid:a"><div style="opacity:0.3"><img src="cid:b"></div>"#), ["a"])
        XCTAssertEqual(try drawn(#"<img src="cid:a"><div style="visibility:hidden"><img src="cid:b"></div>"#), ["a"])
    }

    /// The case the HTML parser could not see: a style sheet rule.
    func testAStyleSheetRuleIsApplied() throws {
        XCTAssertEqual(try drawn(#"<style>.x{display:none}</style><img src="cid:a"><span class="x"><img src="cid:b"></span>"#), ["a"])
    }

    func testAPhotoUnderACoverIsNotDrawnEvenASeeThroughOne() throws {
        let cover = #"<div style="position:relative"><img src="cid:b" style="width:200px;height:150px">"#
            + #"<div style="position:absolute;inset:0;background:white;pointer-events:none !important"></div></div>"#
        XCTAssertEqual(try drawn(#"<img src="cid:a">"# + cover), ["a"])
    }

    /// The sender cannot claim a hidden photo was drawn: a duplicate `src` put first is the one a browser
    /// keeps, and it carries no mark; nor can a sender write the mark, which is random per run.
    func testADuplicateSrcCannotClaimAHiddenPhoto() throws {
        let raw = #"<img src="cid:a" style="display:none"><img src="data:image/gif;base64,R0lGODlhAQABAAAAACw=" src="cid:a" width="50" height="50">"#
        XCTAssertEqual(try drawn(raw, ids: ["a"]), [])
    }

    /// The pane's own fold is not hiding: one click opens it. It is put back exactly as it was.
    func testAPhotoInTheFoldedQuoteIsDrawnAndTheFoldStays() throws {
        let raw = #"<div>Thanks!</div><div class="gmail_quote"><div class="gmail_attr">On x, A wrote:</div>"#
            + #"<blockquote class="gmail_quote"><p>old</p><img src="cid:b"></blockquote></div>"#
        XCTAssertEqual(try drawn(raw) { web in
            XCTAssertEqual(self.run(web, "document.body.innerText") as? String, "Thanks!", "the fold was not put back")
        }, ["b"])
    }

    /// Every element's own style comes back as it was: the read changes nothing.
    func testTheReadLeavesNoStyleBehind() throws {
        _ = try drawn(#"<p style="color:red">x</p><img src="cid:a">"#) { web in
            let styles = self.run(web, "[...document.querySelectorAll('*')].map(e => e.getAttribute('style') || '').join('|')") as? String
            XCTAssertFalse(styles?.contains("pointer-events") ?? true, styles ?? "")
            XCTAssertTrue(styles?.contains("color: red") ?? false, styles ?? "")
        }
    }

    /// Another message's mark is no use here: a mark that left the app cannot be forged into this email.
    func testOnlyThisMessagesMarkCounts() throws {
        XCTAssertEqual(try drawn(#"<img src="cid:a">"#, checkedMark: InlineImageHTML.mark(accountId: "acct", messageId: "m2")), [])
    }

    /// A shadow or outline paints over its neighbours where no hit test looks (security review).
    func testAShadowOrOutlineAnywhereMeansNothingDrawn() throws {
        XCTAssertEqual(try drawn(#"<img src="cid:a"><div style="box-shadow:0 0 0 2000px white">x</div>"#), [])
        XCTAssertEqual(try drawn(#"<img src="cid:a"><div style="outline:2000px solid white">x</div>"#), [])
        XCTAssertEqual(try drawn(#"<img src="cid:a"><p style="text-shadow:0 0 1px red">x</p>"#), [])
        XCTAssertEqual(try drawn(#"<img src="cid:a"><div style="outline:none">x</div>"#), ["a"], "no outline is fine")
    }

    func testAMessageNotOnScreenCannotSay() async {
        let answer = await EmailSelection.shared.visiblePhotos(in: MessageRef(accountId: "x", id: "nowhere"))
        XCTAssertNil(answer)
    }

    // MARK: The quote follows the answer

    /// What was drawn only takes photos away: the HTML rules still apply (security review, 2026-11-03),
    /// since a style sheet can cover a photo where the view's hit test does not look.
    func testWhatWasDrawnOnlyRestricts() {
        let hidden = #"<img src="cid:a"><div style="display:none"><img src="cid:b"></div>"#
        XCTAssertEqual(RichTextImport.contentIDs(in: hidden, quoting: true), ["a", "b"], "the parser cannot see the hidden ancestor")
        XCTAssertEqual(RichTextImport.contentIDs(in: hidden, quoting: true, drawn: ["a"]), ["a"], "the view can")
        let sheet = #"<style>p{}</style><img src="cid:a">"#
        XCTAssertEqual(RichTextImport.contentIDs(in: sheet, quoting: true, drawn: ["a"]), [], "a style sheet still means none")
        XCTAssertEqual(RichTextImport.contentIDs(in: #"<img src="cid:a" style="filter:blur(1px)">"#, quoting: true, drawn: ["a"]), [])
    }

    func testAReplyQuotesOnlyTheDrawnPhotos() async throws {
        let s = try MailStore()
        try await s.upsertThreads([Thread(id: "T")])
        try await s.upsertMessages([Message(id: "m1", threadId: "T", sender: "Jane <jane@x.com>", subject: "Photos",
                                            internalDate: Date(timeIntervalSince1970: 1))])
        let html = #"<p>One</p><img src="cid:a"><div style="display:none"><img src="cid:b"></div>"#
        try await s.setBody(MessageBody(messageId: "m1", html: html, plain: "One"), messageID: "m1")
        for id in ["a", "b"] {
            let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).png")
            try photo.data.write(to: file)
            try await s.upsertInlineImage(InlineImage(messageId: "m1", contentId: id, mimeType: "image/png", filePath: file.path))
        }
        let m = await ComposeModel(intent: .reply(parentID: "m1"), store: s, composing: ComposeModelTests.FakeComposing(),
                                   drawnPhotos: ["a"])
        XCTAssertEqual(RichTextHTML.inlineImages(in: m.body).compactMap(\.contentID), ["a"])
        let none = await ComposeModel(intent: .reply(parentID: "m1"), store: s, composing: ComposeModelTests.FakeComposing(),
                                      drawnPhotos: [])
        XCTAssertTrue(RichTextHTML.inlineImages(in: none.body).isEmpty)
        XCTAssertTrue(none.body.string.contains("> One"), none.body.string.debugDescription)
    }
}
