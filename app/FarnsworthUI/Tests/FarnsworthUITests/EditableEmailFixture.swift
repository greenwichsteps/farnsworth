import XCTest
import AppKit
import WebKit
@testable import FarnsworthUI

/// A REAL `PaneScrollingWebView` with the production configuration (page JavaScript off), loaded with a
/// sanitized email document and made first responder in a window: the GRE-404 inputContext signal is
/// only meaningful on a loaded view whose web process has reported its editor state.
@MainActor
final class EditableEmailFixture: NSObject, WKNavigationDelegate {
    let web: PaneScrollingWebView
    let window: NSWindow
    private var finished = false
    private var cont: CheckedContinuation<Void, Never>?

    /// Built from `EmailWebView.makeConfiguration`, so page JavaScript is off exactly as in production.
    /// WITHOUT our user scripts by default: the read-only script (`EmailReadOnly`) would make every route
    /// non-editable, leaving the router tests nothing to prove the `inputContext` layer on.
    /// `readOnlyScript: true` keeps production's scripts.
    init(readOnlyScript: Bool = false, folds: Bool = false) {
        let frame = NSRect(x: 0, y: 0, width: 400, height: 300)
        let config = EmailWebView.makeConfiguration(handler: IgnoredHeight(), folds: folds)
        if !readOnlyScript { config.userContentController.removeAllUserScripts() }
        XCTAssertFalse(config.defaultWebpagePreferences.allowsContentJavaScript, "the email's own JS must stay off")
        web = PaneScrollingWebView(frame: frame, configuration: config)
        window = NSWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: false)
        super.init()
        window.isReleasedWhenClosed = false
        window.contentView = web
        web.navigationDelegate = self
    }

    /// The height (and, folding, the quote) handler the configuration installs; unused here.
    private final class IgnoredHeight: NSObject, WKScriptMessageHandler {
        func userContentController(_ u: WKUserContentController, didReceive m: WKScriptMessage) {}
    }

    nonisolated func webView(_ w: WKWebView, didFinish n: WKNavigation!) {
        MainActor.assumeIsolated { finished = true; cont?.resume(); cont = nil }
    }

    /// Loads `html`, waits for the load, makes the view first responder.
    ///
    /// UNSANITIZED by default, in the production wrapper (CSP, base style): the GRE-404 router tests prove
    /// the router's `inputContext` layer ALONE, and since 2026-10-14 the sanitizer removes every editable
    /// route, so a sanitized load would leave them nothing to test. `sanitized: true` is the production
    /// document, for the sanitizer's own proof (`SanitizedEmailIsNotEditableTests`).
    func load(_ html: String, sanitized: Bool = false) async {
        let policy = ImagePolicy.embeddedOnly
        let document = sanitized
            ? EmailSanitizer.document(fromEmailHTML: html, imagePolicy: policy)
            : "<!doctype html><html><head><meta charset=\"utf-8\">"
                + "<meta http-equiv=\"Content-Security-Policy\" content=\"\(EmailSanitizer.csp(for: policy))\">"
                + "<style>\(EmailSanitizer.baseStyle)</style></head><body>\(html)</body></html>"
        finished = false
        web.loadHTMLString(document, baseURL: EmailWebView.baseURL)
        if !finished { await withCheckedContinuation { cont = $0 } }
        XCTAssertTrue(window.makeFirstResponder(web))
        XCTAssertTrue(window.firstResponder === web)
    }

    /// The page's focused element's tag, read from our isolated world (page JS is off).
    func activeTag() async -> String? {
        try? await web.evaluateJavaScript("document.activeElement ? document.activeElement.tagName : null",
                                          in: nil, contentWorld: .world(name: EmailWebView.worldName)) as? String
    }

    /// A script's result as text, run in our isolated world (page JS is off).
    func evaluate(_ script: String) async -> String? {
        guard let r = try? await web.evaluateJavaScript(script, in: nil, contentWorld: .world(name: EmailWebView.worldName))
        else { return nil }
        return "\(r)"
    }

    /// Focuses the element with this id from our isolated world, as a click would.
    func focus(id: String) async {
        _ = try? await web.evaluateJavaScript("document.getElementById('\(id)').focus(); true",
                                              in: nil, contentWorld: .world(name: EmailWebView.worldName))
    }

    /// Waits (bounded) until WebKit has reported editable focus to the UI process. Returns whether it did.
    func waitForInputContext(_ wanted: Bool, timeout: Duration = .seconds(5)) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if (web.inputContext != nil) == wanted { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return (web.inputContext != nil) == wanted
    }

    func close() { window.close() }
}
