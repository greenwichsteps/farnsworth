import XCTest
import WebKit
@testable import FarnsworthUI

/// The launch warm-up web view (reading-pane first-open speed) holds the email view's lockdown: it is
/// the one other web view in the app, and it shares the email view's data store, so a looser
/// configuration here would be a looser configuration for email.
@MainActor
final class EmailWebWarmerTests: XCTestCase {
    func testTheWarmUpViewIsLockedDownLikeTheEmailView() throws {
        EmailWebWarmer.shared.warm()
        let web = try XCTUnwrap(EmailWebWarmer.shared.webView)
        XCTAssertFalse(web.configuration.defaultWebpagePreferences.allowsContentJavaScript, "JavaScript must be off")
        XCTAssertFalse(web.configuration.websiteDataStore.isPersistent, "cookies and caches must not outlive the run")
        XCTAssertTrue(web.configuration.websiteDataStore === EmailWebStore.shared,
                      "the same store as email, so the process it starts is the one email uses")
        XCTAssertNil(web.window, "never on screen")
    }

    func testWarmingTwiceKeepsOneView() {
        EmailWebWarmer.shared.warm()
        let first = EmailWebWarmer.shared.webView
        EmailWebWarmer.shared.warm()
        XCTAssertTrue(first === EmailWebWarmer.shared.webView)
    }
}
