import XCTest
import SwiftUI
import WebKit
@testable import FarnsworthUI

/// A sender's `<img name="body">` is a named property on Document, so `document.body` is that image in
/// every world, and the height read from it was the image's: the email was clipped to a few points
/// (open since GRE-275's final review). The height is read from the document's own `body` getter now.
@MainActor
final class EmailNamedBodyHeightTests: XCTestCase {
    @Observable @MainActor final class Holder {
        var html: String
        var shown = false
        var hasQuote: Bool?
        init(_ html: String) { self.html = html }
    }

    private struct Host: View {
        @Bindable var holder: Holder
        let folds: Bool
        var body: some View {
            if folds {
                EmailMessageView(html: holder.html, imagePolicy: .embeddedOnly,
                                 quoteShown: $holder.shown, onHasQuote: { holder.hasQuote = $0 })
                    .frame(width: 500)
            } else {
                EmailMessageView(html: holder.html, imagePolicy: .embeddedOnly).frame(width: 500)
            }
        }
    }

    private func webView(in view: NSView) -> PaneScrollingWebView? {
        if let w = view as? PaneScrollingWebView { return w }
        for sub in view.subviews { if let w = webView(in: sub) { return w } }
        return nil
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

    /// The settled height of `html` in a view hosted as production hosts it.
    private func height(_ html: String, folds: Bool, open: Bool = false) throws -> CGFloat {
        let holder = Holder(html)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 900),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = NSHostingView(rootView: Host(holder: holder, folds: folds))
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        let web = try XCTUnwrap(webView(in: window.contentView!))
        if folds { wait { holder.hasQuote != nil } }
        settle(web)
        if open { holder.shown = true; settle(web) }
        let h = web.frame.height
        withExtendedLifetime(window) {}
        return h
    }

    private let pixel = "data:image/gif;base64,R0lGODlhAQABAAAAACw="
    private var lines: String { String(repeating: "<p>a line of the email</p>", count: 40) }

    func testANamedBodyImageDoesNotClipTheEmail() throws {
        let named = try height("<img name=\"body\" src=\"\(pixel)\" width=\"10\" height=\"10\">" + lines, folds: false)
        let plain = try height("<img src=\"\(pixel)\" width=\"10\" height=\"10\">" + lines, folds: false)
        XCTAssertGreaterThan(plain, 600, "the fixture must be tall")
        XCTAssertEqual(named, plain, accuracy: 2)
    }

    /// The folding view posts its height from the same script, and opening the fold re-measures.
    func testANamedBodyImageDoesNotClipAFoldedEmailOrItsOpenedQuote() throws {
        let quote = "<div class=\"gmail_quote\"><div class=\"gmail_attr\">On x, A wrote:</div><blockquote class=\"gmail_quote\">"
            + lines + "</blockquote></div>"
        let named = "<img name=\"body\" src=\"\(pixel)\" width=\"10\" height=\"10\">" + lines + quote
        let plain = "<img src=\"\(pixel)\" width=\"10\" height=\"10\">" + lines + quote
        XCTAssertEqual(try height(named, folds: true), try height(plain, folds: true), accuracy: 2)
        let openPlain = try height(plain, folds: true, open: true)
        XCTAssertGreaterThan(openPlain, try height(plain, folds: true) + 300)
        XCTAssertEqual(try height(named, folds: true, open: true), openPlain, accuracy: 2)
    }
}
