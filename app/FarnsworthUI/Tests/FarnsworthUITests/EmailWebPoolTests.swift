import XCTest
import SwiftUI
import WebKit
@testable import FarnsworthUI

/// Open probe, 2026-12-30: the first load into a new web view attaches a WebKit content process, and that
/// registers every installed font, about 50 ms on the main thread on a Mac with 130 user fonts, on every
/// email opened. A few views are now made and warmed ahead (`EmailWebPool`). Each is used for ONE email,
/// never recycled, and gets exactly the email view's lockdown; these tests hold both.
@MainActor
final class EmailWebPoolTests: XCTestCase {
    private final class Sink: NSObject, WKScriptMessageHandler {
        func userContentController(_ u: WKUserContentController, didReceive m: WKScriptMessage) {}
    }

    func testAWarmedViewIsLockedDownAndHoldsNothingOfOurs() {
        let web = EmailWebPool.makeWarm()
        XCTAssertFalse(web.configuration.defaultWebpagePreferences.allowsContentJavaScript)
        XCTAssertTrue(web.configuration.websiteDataStore === EmailWebStore.shared)
        XCTAssertFalse(web.configuration.websiteDataStore.isPersistent)
        XCTAssertFalse(web.allowsLinkPreview)
        XCTAssertTrue(web.configuration.userContentController.userScripts.isEmpty, "no script before it is adopted")
        XCTAssertNil(web.window, "never on screen until adopted")
    }

    /// The two ways an email view is made, from the pool or fresh, end with the same scripts in the same order.
    func testAPooledViewAndAFreshViewGetTheSameScripts() {
        for folds in [false, true] {
            let pool = EmailWebPool(size: 1)
            pool.fill()
            let pooled = EmailWebView.makeWebView(handler: Sink(), folds: folds, pool: pool)
            let fresh = EmailWebView.makeWebView(handler: Sink(), folds: folds, pool: EmailWebPool(size: 0))
            for web in [pooled, fresh] {
                let scripts = web.configuration.userContentController.userScripts
                XCTAssertEqual(scripts.map(\.source), EmailWebView.installedScripts(folds: folds))
                XCTAssertTrue(scripts.allSatisfy { $0.injectionTime == .atDocumentEnd && $0.isForMainFrameOnly })
                XCTAssertFalse(web.configuration.defaultWebpagePreferences.allowsContentJavaScript)
                XCTAssertTrue(web.configuration.websiteDataStore === EmailWebStore.shared)
                XCTAssertFalse(web.allowsLinkPreview)
            }
        }
    }

    func testEachViewIsHandedOutOnce() {
        let pool = EmailWebPool(size: 2)
        pool.fill()
        let a = pool.take(), b = pool.take()
        XCTAssertNotNil(a)
        XCTAssertNotNil(b)
        XCTAssertFalse(a === b)
        XCTAssertNil(pool.take(), "two made, two taken")
    }

    func testAPooledViewIsUsedWhenThereIsOne() {
        let pool = EmailWebPool(size: 1)
        pool.fill()
        let waiting = pool.ready.first
        let web = EmailWebView.makeWebView(handler: Sink(), folds: false, pool: pool)
        XCTAssertTrue(web === waiting)
    }

    /// Our scripts and handlers are installed AFTER the warm-up load, so the email's load must still run
    /// them. The quote fold's "has a quote" report comes only from an installed script through an
    /// installed handler (the height alone would not prove it: `didFinish` measures without the scripts).
    func testAnAdoptedViewStillRunsOurScripts() async throws {
        final class Box { var hasQuote: Bool? }
        let box = Box()
        let coordinator = EmailWebView.Coordinator(height: .constant(0))
        coordinator.onHasQuote = { box.hasQuote = $0 }
        let pool = EmailWebPool(size: 1)
        pool.fill()
        let warm = try XCTUnwrap(pool.ready.first)
        for _ in 0..<100 where warm.isLoading || warm.url == nil { try await Task.sleep(for: .milliseconds(20)) }
        let web = EmailWebView.makeWebView(handler: coordinator, folds: true, pool: pool)
        XCTAssertTrue(web === warm)
        web.frame = NSRect(x: 0, y: 0, width: 400, height: 100)
        web.navigationDelegate = coordinator
        coordinator.load(web, html: "<p>Reply</p><blockquote>On Monday, someone wrote: earlier</blockquote>",
                         imagePolicy: .embeddedOnly)
        for _ in 0..<100 where box.hasQuote == nil { try await Task.sleep(for: .milliseconds(30)) }
        XCTAssertEqual(box.hasQuote, true, "the quote fold script did not report through its handler")
        EmailWebView.dismantleNSView(web, coordinator: coordinator)
    }
}
