import XCTest
import SwiftUI
import AppKit
import MailStore
@testable import FarnsworthUI

/// The client step links the site's setup guide (founder, 2026-12-11: "build the link"). The step asked for a
/// client file and never said where one comes from; the guide is `app/own-client-setup.md`, published at
/// farnsworthsteps.com/setup, and the link uses the site's own words for it.
///
/// A headless SwiftUI view builds no accessibility tree (tried 2026-12-11: the walk found nothing at all, open
/// step or closed), so where the link sits is checked in the view's source, as `SubscriptionCardTests` does, and
/// how it looks in the public build's sign-in screen (`FW_RENDER_DIR=/some/dir swift test --filter
/// OwnClientStepViewTests`; `SessionScreenHeightTests` renders our build, where the step starts closed).
final class OwnClientStepViewTests: XCTestCase {
    func testTheGuideIsTheSitesSetupPageInTheSitesWords() {
        XCTAssertEqual(OwnClientStepView.setupGuideURL.absoluteString, "https://farnsworthsteps.com/setup/")
        XCTAssertEqual(OwnClientStepView.setupGuideTitle, "How to set it up")
    }

    /// The secret shows as dots: someone signing in again finds their account's client filled back in, and a
    /// screenshot or a shared screen of the sign-in should not carry the secret (final review, 2026-12-11). The ID
    /// stays readable, so a wrong client can still be told apart.
    func testTheClientSecretIsHiddenAndTheIDIsNot() throws {
        let source = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/FarnsworthUI/Views/OwnClientStepView.swift")
        let text = try String(contentsOf: source, encoding: .utf8)
        XCTAssertTrue(text.contains("SecureField(\"Client secret\", text: $step.clientSecret)"), "the secret is in plain text")
        XCTAssertFalse(text.contains("TextField(\"Client secret\""), "a second, plain field for the secret")
        XCTAssertTrue(text.contains("TextField(\"Client ID\", text: $step.clientID)"), "the ID field is gone or hidden")
    }

    /// In the fields (the open step: from the start in the public build, behind its own link in ours), right
    /// under the line asking for the client file; never in the closed step, before anyone asked.
    func testTheLinkSitsUnderTheExplanationInTheOpenStep() throws {
        let source = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/FarnsworthUI/Views/OwnClientStepView.swift")
        let text = try String(contentsOf: source, encoding: .utf8)
        let fieldsStart = try XCTUnwrap(text.range(of: "private var fields: some View {"), "no fields view")
        let body = text[..<fieldsStart.lowerBound]
        let fields = text[fieldsStart.upperBound...]
        let link = "Link(Self.setupGuideTitle, destination: Self.setupGuideURL)"
        XCTAssertFalse(body.contains(link), "the guide link shows before the step is open")
        let explanation = try XCTUnwrap(fields.range(of: "Text(Self.explanation)"), "no explanation in the fields")
        let linkAt = try XCTUnwrap(fields.range(of: link), "no guide link in the fields")
        let fileButton = try XCTUnwrap(fields.range(of: "Button(\"Choose Client File…\")"), "no file button")
        XCTAssertTrue(explanation.upperBound <= linkAt.lowerBound && linkAt.upperBound <= fileButton.lowerBound,
                      "the guide link belongs between the explanation and the file button")
    }

    /// The sign-in screen as the public build shows it (no client of ours, so the step is open from the start),
    /// in both appearances, to look at. Writes nothing unless FW_RENDER_DIR is set.
    @MainActor
    func testRenderThePublicBuildsSignInScreen() throws {
        guard let out = ProcessInfo.processInfo.environment["FW_RENDER_DIR"] else { return }
        let step = OwnClientStepModel(reader: OwnClientStepModelTests.FakeReader(hasBuiltInClient: false))
        for dark in [false, true] {
            let root = OnboardingView(initial: Set(GoogleService.allCases), ownClient: step) { _, _ in }
                .environment(\.palette, dark ? .dark : .light)
                .environment(\.colorScheme, dark ? .dark : .light)
                .frame(minWidth: 600).windowHeightFloor(440)
            let host = NSHostingView(rootView: root)
            host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            host.frame = NSRect(origin: .zero, size: NSSize(width: 600, height: host.fittingSize.height))
            host.layoutSubtreeIfNeeded()
            let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            try XCTUnwrap(rep.representation(using: .png, properties: [:]))
                .write(to: URL(fileURLWithPath: out).appendingPathComponent("sign-in-own-project-\(dark ? "dark" : "light").png"))
        }
    }
}
