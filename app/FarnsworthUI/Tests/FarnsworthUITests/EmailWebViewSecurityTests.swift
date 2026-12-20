import XCTest
import WebKit
@testable import FarnsworthUI

/// The email web view's security lines (CLAUDE.md: re-check on any edit to EmailWebView.swift), pinned
/// as tests for the first time (GRE-275 Task 1), before the quote fold adds a script to its world.
@MainActor
final class EmailWebViewSecurityTests: XCTestCase {
    private final class Sink: NSObject, WKScriptMessageHandler {
        func userContentController(_ u: WKUserContentController, didReceive m: WKScriptMessage) {}
    }

    func testPageJavaScriptIsOff() {
        let config = EmailWebView.makeConfiguration(handler: Sink())
        XCTAssertFalse(config.defaultWebpagePreferences.allowsContentJavaScript)
    }

    func testTheStoreIsTheSharedNonPersistentOne() {
        let config = EmailWebView.makeConfiguration(handler: Sink())
        XCTAssertTrue(config.websiteDataStore === EmailWebStore.shared)
        XCTAssertFalse(config.websiteDataStore.isPersistent)
    }

    func testOnlyTheKnownScriptsAreInstalledAtDocumentEndInTheMainFrame() {
        for folds in [false, true] {
            let scripts = EmailWebView.makeConfiguration(handler: Sink(), folds: folds).userContentController.userScripts
            XCTAssertEqual(scripts.map(\.source), EmailWebView.installedScripts(folds: folds))
            XCTAssertTrue(scripts.allSatisfy { $0.injectionTime == .atDocumentEnd && $0.isForMainFrameOnly })
        }
        XCTAssertEqual(EmailWebView.installedScripts(folds: true),
                       [EmailQuoteFold.script, EmailReadOnly.script, EmailWebView.heightScript,
                        EmailHorizontalScroll.script],
                       "read-only after the fold (it pins the fold's spans), then the height, then the sideways position")
        XCTAssertEqual(EmailWebView.installedScripts(folds: false),
                       [EmailReadOnly.script, EmailWebView.heightScript, EmailHorizontalScroll.script])
        XCTAssertEqual(EmailWebView.worldName, "farnsworth-measure")
    }

    func testFoldingKeepsJavaScriptOffAndTheSameStore() {
        let config = EmailWebView.makeConfiguration(handler: Sink(), folds: true)
        XCTAssertFalse(config.defaultWebpagePreferences.allowsContentJavaScript)
        XCTAssertTrue(config.websiteDataStore === EmailWebStore.shared)
    }

    func testTheDocumentHasNoBaseURL() { XCTAssertNil(EmailWebView.baseURL) }

    /// Review 7-display-security #1: a force click (or Look Up) on a link would preview the sender's
    /// page in a web view WebKit makes itself, which never asks `decide`, so the sender saw the visit.
    func testAForceClickDoesNotPreviewALink() {
        let web = PaneScrollingWebView(frame: .zero, configuration: WKWebViewConfiguration())
        XCTAssertFalse(web.allowsLinkPreview)
    }

    func testNavigationPolicy() {
        let https = URL(string: "https://x.com")!
        XCTAssertEqual(EmailWebView.decide(navigationType: .other, url: nil), .allow)
        XCTAssertEqual(EmailWebView.decide(navigationType: .other, url: URL(string: "about:blank")), .allow)
        XCTAssertEqual(EmailWebView.decide(navigationType: .linkActivated, url: https), .openExternally(https))
        for scheme in ["mailto:a@b.com", "tel:123", "http://x.com"] {
            let u = URL(string: scheme)!
            XCTAssertEqual(EmailWebView.decide(navigationType: .linkActivated, url: u), .openExternally(u))
        }
        XCTAssertEqual(EmailWebView.decide(navigationType: .linkActivated, url: URL(string: "javascript:alert(1)")), .cancel)
        XCTAssertEqual(EmailWebView.decide(navigationType: .linkActivated, url: URL(string: "file:///etc/passwd")), .cancel)
        XCTAssertEqual(EmailWebView.decide(navigationType: .other, url: https), .cancel, "an automatic redirect must not open")
        XCTAssertEqual(EmailWebView.decide(navigationType: .formSubmitted, url: https), .cancel)
    }
}
