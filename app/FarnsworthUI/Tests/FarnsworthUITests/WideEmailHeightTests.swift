import XCTest
import WebKit
@testable import FarnsworthUI

/// An email wider than the pane scrolls sideways inside its view, and with classic scroll bars (a mouse
/// attached, or "Always" in System Settings) that horizontal bar takes height from the view. The height
/// we give the view must include it, or the email is that much short and scrolls vertically inside the
/// pane too (live 2026-11-06: a wide signature in an opened quote showed both bars).
///
/// The test machine may use overlay scroll bars, which take no space, so each fixture styles
/// `::-webkit-scrollbar`: WebKit then draws a bar that takes space whatever the system setting.
@MainActor
final class WideEmailHeightTests: XCTestCase {
    private final class Box: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
        var height: Double?
        var finished = false
        func userContentController(_ u: WKUserContentController, didReceive m: WKScriptMessage) {
            if m.name == "height", let n = m.body as? NSNumber { height = n.doubleValue }
        }
        func webView(_ w: WKWebView, didFinish n: WKNavigation!) { finished = true }
    }

    private static let bars = "<style>::-webkit-scrollbar{width:15px;height:15px;background:#ddd}</style>"
    private static let wide = "<div style=\"width:2000px\">wide</div>"
    private static let lines = String(repeating: "<p>line</p>", count: 10)

    private func load(_ body: String, folds: Bool) async throws -> (WKWebView, Box) {
        let box = Box()
        let web = WKWebView(frame: NSRect(x: 0, y: 0, width: 400, height: 300),
                            configuration: EmailWebView.makeConfiguration(handler: box, folds: folds))
        web.navigationDelegate = box
        web.loadHTMLString(EmailSanitizer.document(fromEmailHTML: body, imagePolicy: .embeddedOnly), baseURL: nil)
        for _ in 0..<300 where !(box.finished && box.height != nil) { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertNotNil(box.height, "no height message")
        return (web, box)
    }

    private func eval(_ web: WKWebView, _ js: String) async throws -> Double {
        let v = try await web.evaluateJavaScript(js, in: nil, contentWorld: .world(name: EmailWebView.worldName))
        return try XCTUnwrap((v as? NSNumber)?.doubleValue, js)
    }

    /// Sizes the view to `height` as the pane does, then returns how far the document still overflows
    /// vertically (0 when it fits) and the horizontal bar's thickness (the guard that the bar is real).
    private func fit(_ web: WKWebView, to height: Double) async throws -> (overflow: Double, bar: Double) {
        web.frame.size.height = height
        // Until the page has laid out at the new size (up to 10 s), not a fixed 200 ms.
        for _ in 0..<500 where try await eval(web, "window.innerHeight") != height.rounded() {
            try await Task.sleep(for: .milliseconds(20))
        }
        let overflow = try await eval(web, "document.scrollingElement.scrollHeight - document.scrollingElement.clientHeight")
        let bar = try await eval(web, "window.innerHeight - document.scrollingElement.clientHeight")
        return (overflow, bar)
    }

    func testAWideEmailIsGivenRoomForItsHorizontalBar() async throws {
        let (web, box) = try await load(Self.bars + Self.wide + Self.lines, folds: false)
        let (overflow, bar) = try await fit(web, to: try XCTUnwrap(box.height))
        XCTAssertGreaterThan(bar, 0, "the fixture must draw a horizontal bar that takes space")
        XCTAssertLessThanOrEqual(overflow, 0, "the email must fit its view: no vertical scrolling inside the pane")
    }

    func testAWideQuoteOpenedIsGivenRoomForItsHorizontalBar() async throws {
        let body = Self.bars + "<div>Thanks</div><div class=\"gmail_quote\"><div class=\"gmail_attr\">On x, A wrote:</div>"
            + "<blockquote class=\"gmail_quote\">" + Self.wide + Self.lines + "</blockquote></div>"
        let (web, _) = try await load(body, folds: true)
        web.frame.size.height = 2000   // tall while opening, as the pane is before it re-measures
        let shown = try await eval(web, EmailQuoteFold.setHidden(false))
        let (overflow, bar) = try await fit(web, to: shown)
        XCTAssertGreaterThan(bar, 0, "the opened quote must draw a horizontal bar that takes space")
        XCTAssertLessThanOrEqual(overflow, 0, "the opened quote must fit its view")
    }

    func testANarrowEmailGetsExactlyItsHeight() async throws {
        let (web, box) = try await load(Self.bars + Self.lines, folds: false)
        let scroll = try await eval(web, "document.body.scrollHeight")
        XCTAssertEqual(try XCTUnwrap(box.height), scroll, accuracy: 0.5, "no bar, nothing added")
    }
}
