import AppKit
import WebKit

/// Starts WebKit's content process at launch, so the FIRST email opened costs what every later one
/// does (GRE-515 follow-up, measured 2026-09-28 in a fresh process per run: the first real load took
/// 148-472 ms cold and ~70 ms after a warm-up, the same as any later open).
///
/// One hidden web view, never on screen, configured like `EmailWebView`: content JavaScript off, the
/// same non-persistent `EmailWebStore`, and a document built by `EmailSanitizer` (so its CSP applies)
/// from an EMPTY body with a nil base URL. It loads nothing remote and runs no script; its only job
/// is to exist, which keeps the content process alive for the app's lifetime. That process is the one
/// the first opened email would start anyway.
///
/// Deliberately NOT in `EmailWebView.swift`, whose security lines are re-checked on every edit
/// (CLAUDE.md); nothing about the email view itself changes.
@MainActor
final class EmailWebWarmer {
    static let shared = EmailWebWarmer()
    private(set) var webView: WKWebView?

    /// Idempotent: the first call creates and loads the view, later calls do nothing.
    func warm() {
        guard webView == nil else { return }
        let config = WKWebViewConfiguration()
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        config.websiteDataStore = EmailWebStore.shared
        let web = WKWebView(frame: NSRect(x: 0, y: 0, width: 1, height: 1), configuration: config)
        web.loadHTMLString(EmailSanitizer.document(fromEmailHTML: "", imagePolicy: .embeddedOnly), baseURL: nil)
        webView = web
    }
}
