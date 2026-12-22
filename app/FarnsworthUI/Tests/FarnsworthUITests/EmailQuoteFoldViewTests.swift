import XCTest
import SwiftUI
import WebKit
@testable import FarnsworthUI

/// The quote fold wired into the email view (GRE-275 Task 3), hosted as production hosts it.
@MainActor
final class EmailQuoteFoldViewTests: XCTestCase {
    @Observable @MainActor final class Holder {
        var html: String
        var policy: ImagePolicy = .embeddedOnly
        var shown = false
        var hasQuote: Bool? { didSet { history.append(hasQuote) } }
        var history: [Bool?] = []
        init(_ html: String) { self.html = html }
    }

    private struct Host: View {
        @Bindable var holder: Holder
        let folds: Bool
        var body: some View {
            if folds {
                EmailMessageView(html: holder.html, imagePolicy: holder.policy,
                                 quoteShown: $holder.shown, onHasQuote: { holder.hasQuote = $0 })
                    .frame(width: 500)
            } else {
                EmailMessageView(html: holder.html, imagePolicy: holder.policy).frame(width: 500)
            }
        }
    }

    private let reply = "<div>Thanks!</div><div class=\"gmail_quote\"><div class=\"gmail_attr\">On x, A wrote:</div>"
        + "<blockquote class=\"gmail_quote\">" + String(repeating: "<p>old line</p>", count: 30) + "</blockquote></div>"

    private func webView(in view: NSView) -> PaneScrollingWebView? {
        if let w = view as? PaneScrollingWebView { return w }
        for sub in view.subviews { if let w = webView(in: sub) { return w } }
        return nil
    }

    private func host(_ holder: Holder, folds: Bool = true) throws -> (NSWindow, PaneScrollingWebView) {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 900),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = NSHostingView(rootView: Host(holder: holder, folds: folds))
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        return (window, try XCTUnwrap(webView(in: window.contentView!)))
    }

    private func wait(_ condition: () -> Bool, seconds: Double = 8) {
        let end = Date().addingTimeInterval(seconds)
        while !condition(), Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
    }

    /// Pumps the run loop until the view's height has held still for half a second with nothing loading
    /// (10 s cap). A fixed wait here was a guess at how fast WebKit lays out, which a slow runner can lose.
    private func settle(_ web: WKWebView) {
        let end = Date().addingTimeInterval(10)
        var last = -1.0, stillSince = Date()
        while Date() < end {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            let h = web.frame.height
            if h != last || web.isLoading { last = h; stillSince = Date() }
            else if Date().timeIntervalSince(stillSince) >= 0.5 { return }
        }
    }

    /// Synchronous on purpose: these tests pump the run loop, and an `async` test running on the main
    /// actor starves the main-queue work WebKit and SwiftUI need (probed: nothing loaded at all).
    private func text(_ web: WKWebView) -> String {
        var out: String?
        web.evaluateJavaScript("document.body.innerText", in: nil, in: .world(name: EmailWebView.worldName)) { result in
            out = (try? result.get()) as? String ?? ""
        }
        wait { out != nil }
        return out ?? ""
    }

    func testAQuotedEmailReportsItsQuoteAndStartsFolded() throws {
        let holder = Holder(reply)
        let (window, web) = try host(holder)
        wait { holder.hasQuote != nil }
        XCTAssertEqual(holder.hasQuote, true)
        let shown = text(web)
        XCTAssertTrue(shown.contains("Thanks!")); XCTAssertFalse(shown.contains("old line"))
        withExtendedLifetime(window) {}
    }

    func testShowingTheQuoteGrowsTheViewAndHidingShrinksIt() throws {
        let holder = Holder(reply)
        let (window, web) = try host(holder)
        wait { holder.hasQuote != nil }
        settle(web)
        let folded = web.frame.height
        holder.shown = true
        settle(web)
        let open = web.frame.height
        XCTAssertGreaterThan(open, folded + 100, "showing the quote did not grow the view")
        holder.shown = false
        settle(web)
        XCTAssertEqual(web.frame.height, folded, accuracy: 1)
        withExtendedLifetime(window) {}
    }

    func testAReloadKeepsTheQuoteShown() throws {
        let holder = Holder(reply)
        let (window, web) = try host(holder)
        wait { holder.hasQuote != nil }
        holder.shown = true
        settle(web)
        let open = web.frame.height
        holder.history = []
        holder.policy = .remoteAllowed     // a policy change reloads the document
        settle(web)
        XCTAssertFalse(holder.history.contains(false), "Load images must not flicker the toggle away")
        let shown = text(web)
        XCTAssertTrue(shown.contains("old line"), "the reload folded a quote the user had opened")
        XCTAssertEqual(web.frame.height, open, accuracy: 2)
        withExtendedLifetime(window) {}
    }

    /// Review finding 1: `didFinish` waits for every image, so re-opening the quote only there hid it
    /// (and shrank the pane) until the slowest remote image arrived. The image here never arrives
    /// (an unroutable address), so the document stays loading; the quote must be open anyway.
    func testAReloadReopensTheQuoteBeforeImagesFinish() throws {
        let holder = Holder("<img src=\"https://10.255.255.1/never.png\" width=\"10\" height=\"10\">" + reply)
        let (window, web) = try host(holder)
        wait { holder.hasQuote != nil }
        holder.shown = true
        settle(web)
        holder.policy = .remoteAllowed     // reload; now the image request hangs
        wait({ web.isLoading }, seconds: 2)
        wait({ self.text(web).contains("old line") }, seconds: 10)   // the image never loads, so no height settles
        XCTAssertTrue(web.isLoading, "the fixture needs the load to still be in flight")
        XCTAssertTrue(text(web).contains("old line"), "the quote stayed hidden until every image loaded")
        withExtendedLifetime(window) {}
    }

    func testAToggleDuringALoadAppliesAfterIt() throws {
        let holder = Holder("<div>first</div>")
        let (window, web) = try host(holder)
        wait { holder.hasQuote != nil }
        holder.html = reply
        holder.shown = true                // in the same turn as the new document
        wait({ self.text(web).contains("old line") }, seconds: 10)
        let shown = text(web)
        XCTAssertTrue(shown.contains("old line"), "a toggle made during a load was lost")
        withExtendedLifetime(window) {}
    }

    func testTheSignaturePreviewHasNoToggle() throws {
        let holder = Holder(reply)
        let (window, web) = try host(holder, folds: false)
        settle(web)
        let shown = text(web)
        XCTAssertTrue(shown.contains("old line"), "a view that does not fold folded")
        XCTAssertNil(holder.hasQuote)
        XCTAssertFalse(EmailWebView.installedScripts(folds: false).contains(EmailQuoteFold.script))
        withExtendedLifetime(window) {}
    }

    /// Minor 4: a new document clears the old one's "has a quote" at once, so a "•••" never stands for a
    /// document that is no longer shown (it comes back when the new one reports its own quote).
    func testANewDocumentClearsTheOldQuoteUntilItReportsItsOwn() throws {
        let holder = Holder(reply)
        let (window, _) = try host(holder)
        wait { holder.hasQuote == true }
        holder.history = []
        holder.html = reply + "<p>edited</p>"
        wait { holder.history.last == true }
        XCTAssertEqual(holder.history, [false, true])
        withExtendedLifetime(window) {}
    }
}
