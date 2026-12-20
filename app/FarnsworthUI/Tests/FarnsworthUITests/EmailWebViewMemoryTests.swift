import XCTest
import SwiftUI
import WebKit
@testable import FarnsworthUI

/// Memory pass, 2026-12-04, measured on the mini: every email opened left its `EmailWebView.Coordinator`
/// alive until the app quit, and with it `loadedHTML`, the whole message. WebKit's user content
/// controller holds a script message handler STRONGLY and outlives the web view, so the coordinator,
/// registered as the handler, could never go. About 135 KB a message, 4 MB for 30.
@MainActor
final class EmailWebViewMemoryTests: XCTestCase {
    func testAnEmailViewTakenDownReleasesItsCoordinator() async throws {
        weak var released: EmailWebView.Coordinator?
        do {
            let coordinator = EmailWebView.Coordinator(height: .constant(0))
            released = coordinator
            let web = PaneScrollingWebView(frame: NSRect(x: 0, y: 0, width: 400, height: 300),
                                           configuration: EmailWebView.makeConfiguration(handler: coordinator,
                                                                                         folds: true))
            web.navigationDelegate = coordinator
            coordinator.load(web, html: "<p>Hello</p><blockquote>quoted</blockquote>", imagePolicy: .embeddedOnly)
            for _ in 0..<100 where web.isLoading || web.url == nil {
                try await Task.sleep(for: .milliseconds(50))
            }
            try await Task.sleep(for: .milliseconds(200))   // the height message and didFinish's measure
            EmailWebView.dismantleNSView(web, coordinator: coordinator)
        }
        for _ in 0..<20 where released != nil { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertNil(released, "the coordinator (and the email's HTML it holds) must go with its view")
    }

    /// The weak go-between alone suffices, so a view SwiftUI drops without `dismantleNSView` frees it too.
    func testTheControllerDoesNotKeepItsHandler() async throws {
        weak var released: EmailWebView.Coordinator?
        var controller: WKUserContentController?
        do {
            let coordinator = EmailWebView.Coordinator(height: .constant(0))
            released = coordinator
            controller = EmailWebView.makeConfiguration(handler: coordinator, folds: true).userContentController
        }
        XCTAssertNotNil(controller)
        XCTAssertNil(released, "a content controller still alive must not keep the coordinator")
    }
}
