import XCTest
import AppKit
import WebKit
@testable import FarnsworthUI

/// Does warming one hidden web view make the FIRST real email load faster? Measured, one fresh
/// process per run, because the cost in question is the WebContent process launch, which a warm
/// test process has already paid. Opt-in.
///
///     FARNSWORTH_WARMUP_PROBE=cold|warm swift test --package-path app/FarnsworthUI --filter WebViewWarmUpProbe
@MainActor
final class WebViewWarmUpProbeTests: XCTestCase {
    private final class Finish: NSObject, WKNavigationDelegate {
        private var cont: CheckedContinuation<Void, Never>?
        private var done = false
        func wait() async { if done { return }; await withCheckedContinuation { cont = $0 } }
        nonisolated func webView(_ w: WKWebView, didFinish n: WKNavigation!) {
            MainActor.assumeIsolated { done = true; cont?.resume(); cont = nil }
        }
    }

    private func load(_ html: String, in window: NSWindow) async -> (WKWebView, Double) {
        let start = ContinuousClock.now
        let config = WKWebViewConfiguration()
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        config.websiteDataStore = EmailWebStore.shared
        let web = WKWebView(frame: NSRect(x: 0, y: 0, width: 600, height: 300), configuration: config)
        let finish = Finish()
        web.navigationDelegate = finish
        window.contentView = web
        web.loadHTMLString(EmailSanitizer.document(fromEmailHTML: html, imagePolicy: .embeddedOnly), baseURL: nil)
        await finish.wait()
        let d = ContinuousClock.now - start
        _ = finish   // kept alive until the load finished
        return (web, Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15)
    }

    func testFirstRealLoad() async throws {
        guard let mode = ProcessInfo.processInfo.environment["FARNSWORTH_WARMUP_PROBE"] else {
            throw XCTSkip("set FARNSWORTH_WARMUP_PROBE=cold or warm")
        }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 300),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        var warm: WKWebView?
        if mode == "warm" {
            let (w, ms) = await load("<p></p>", in: window)
            warm = w
            print(String(format: "WARMUP-PROBE warm-up load %.1f ms", ms))
            try await Task.sleep(for: .milliseconds(500))   // the app would warm at launch, well before a click
        } else if mode == "shipped" {
            // What the app ships: `EmailWebWarmer`, windowless.
            EmailWebWarmer.shared.warm()
            try await Task.sleep(for: .milliseconds(800))
        }
        let (_, first) = await load("<p>Hello,</p><p>This is the first message you open.</p>", in: window)
        print(String(format: "WARMUP-PROBE %@ first real load %.1f ms", mode, first))
        _ = warm
    }
}
