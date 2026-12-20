import XCTest
import SwiftUI
import AppKit
import MailStore
@testable import FarnsworthUI

/// The sign-in screen kept its padding only on paper: the window's `minHeight: 440` (FarnsworthApp) is an
/// outer frame, which REPLACES the content's own minimum, so the ~500pt screen was squeezed into a 440pt
/// window and lost its top and bottom margins (founder, 2026-11-09: the logo sat under the title bar and
/// the button on the bottom edge). Measured as the window measures it: the minimum size an
/// `NSHostingController` reports for the scene's root, wrapped exactly as `FarnsworthApp` wraps it (a
/// window made for that root opened at 540 x 472, the founder's squeezed window).
@MainActor
final class SessionScreenHeightTests: XCTestCase {
    /// The least height the view accepts at a normal width: offered 1pt, it answers with its minimum.
    private func minimumHeight<V: View>(_ view: V) -> CGFloat {
        NSHostingController(rootView: view).sizeThatFits(in: CGSize(width: 600, height: 1)).height
    }

    private var onboarding: some View {
        OnboardingView(initial: Set(GoogleService.allCases), ownClient: OwnClientStepModel(reader: NoGoogleClientReading())) { _, _ in }
    }

    func testTheWindowIsTallEnoughForTheSignInScreenAndItsPadding() {
        let content = minimumHeight(onboarding)
        let framed = minimumHeight(onboarding.frame(minWidth: MailboxColumns.twoColumnFloor).windowHeightFloor(440))
        XCTAssertGreaterThan(content, 440, "the fixture must be taller than the window's floor, or it proves nothing")
        XCTAssertEqual(framed, content, accuracy: 1, "the window's floor must not squeeze the sign-in screen")
    }

    /// The welcome screen's other steps and the signing-in screen with its refusal open, each wrapped as the
    /// window wraps it: none may be squeezed by the floor either (`app/invitation-plan.md`, Task 3).
    func testTheWindowDoesNotSqueezeTheWelcomeStepsOrTheRefusal() {
        let reader = OwnClientStepModelTests.FakeReader(hasBuiltInClient: true)
        let all = Set(GoogleService.allCases)
        let screens: [(String, AnyView)] = [
            ("the choice, not offered", AnyView(SignInWayView(offer: .closedBeta, state: .none(trialUsed: false)) { _ in })),
            ("the choice, offered", AnyView(SignInWayView(offer: .onSale, state: .none(trialUsed: false)) { _ in })),
            ("the paid way's sign-in", AnyView(OnboardingView(initial: all, ownClient: OwnClientStepModel(reader: reader),
                                                              way: .ours, back: {}) { _, _ in })),
            ("signing in again", AnyView(OnboardingView(initial: all, ownClient: OwnClientStepModel(reader: reader), way: .ours,
                                                        returning: .account("someone.with.a.long.name@example.com")) { _, _ in })),
            ("the free way's sign-in", AnyView(OnboardingView(initial: all, ownClient: OwnClientStepModel(reader: reader, startOn: true),
                                                              way: .own, back: {}) { _, _ in })),
        ]
        for (name, screen) in screens {
            let content = minimumHeight(screen)
            let framed = minimumHeight(screen.frame(minWidth: MailboxColumns.twoColumnFloor).windowHeightFloor(440))
            XCTAssertGreaterThan(content, 440, "\(name): \(content) pt, not taller than the window's floor, so this proves nothing")
            XCTAssertEqual(framed, content, accuracy: 1, "\(name): the window's floor must not squeeze it")
        }

        // The signing-in screen with the refusal open is shorter than the floor (389 pt on 2026-12-11), so there
        // is nothing to squeeze: the window simply gets its floor. Should it grow past the floor, move it up.
        let refusal = SigningInView(showsRefusal: true, revealed: true) {}
        let content = minimumHeight(refusal)
        XCTAssertLessThan(content, 440, "the refusal grew past the floor: check it is not squeezed, with the screens above")
        let framed = minimumHeight(refusal.frame(minWidth: MailboxColumns.twoColumnFloor).windowHeightFloor(440))
        XCTAssertEqual(framed, 440, accuracy: 1)
    }

    func testTheOldOuterFrameDidSqueezeIt() {
        // The defect, pinned: if this ever passes, the trap is gone and windowFloor can go.
        XCTAssertEqual(minimumHeight(onboarding.frame(minWidth: 540, minHeight: 440)), 440, accuracy: 1)
    }

    func testTheWidthFloorIsUnchanged() {
        let host = NSHostingController(rootView: SessionScaffold { ProgressView() }.frame(minWidth: 540).windowHeightFloor(440))
        XCTAssertEqual(host.sizeThatFits(in: CGSize(width: 1, height: 600)).width, 540, accuracy: 1)
    }

    func testAShortSessionScreenStillGetsTheFloor() {
        let framed = minimumHeight(SessionScaffold { ProgressView() }.frame(minWidth: 540).windowHeightFloor(440))
        XCTAssertEqual(framed, 440, accuracy: 1)
    }

    /// Google's own button images ship in the package; without them the screen falls back to plain text.
    func testGooglesSignInButtonImagesAreBundled() {
        XCTAssertNotNil(OnboardingView.load("google-signin-light"))
        XCTAssertNotNil(OnboardingView.load("google-signin-dark"))
    }

    /// The first screen is where someone who only uses the free app meets the terms: both pages are linked
    /// there, at the site's own addresses (pre-launch/legal/REVIEW.md, B4).
    func testTheSignInScreenLinksThePrivacyPageAndTheTerms() {
        XCTAssertEqual(OnboardingView.privacyURL.absoluteString, "https://farnsworthsteps.com/privacy/")
        XCTAssertEqual(OnboardingView.termsURL.absoluteString, "https://farnsworthsteps.com/terms/")
    }

    /// The sign-in screen in both appearances, to look at: `FW_RENDER_DIR=/some/dir swift test --filter
    /// SessionScreenHeightTests`. Writes nothing otherwise.
    func testRenderTheSignInScreen() throws {
        guard let out = ProcessInfo.processInfo.environment["FW_RENDER_DIR"] else { return }
        for dark in [false, true] {
            let root = onboarding.environment(\.palette, dark ? .dark : .light)
                .environment(\.colorScheme, dark ? .dark : .light)
                .frame(minWidth: 600).windowHeightFloor(440)
            let host = NSHostingView(rootView: root)
            host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            host.frame = NSRect(origin: .zero, size: NSSize(width: 600, height: host.fittingSize.height))
            host.layoutSubtreeIfNeeded()
            let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            try XCTUnwrap(rep.representation(using: .png, properties: [:]))
                .write(to: URL(fileURLWithPath: out).appendingPathComponent("sign-in-\(dark ? "dark" : "light").png"))
        }
    }
}
