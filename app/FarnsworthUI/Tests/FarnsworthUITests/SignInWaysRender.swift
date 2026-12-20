import XCTest
import SwiftUI
import AppKit
import MailStore
@testable import FarnsworthUI

/// The welcome screens for one build with two ways to sign in (`app/invitation-design.md`): the choice before
/// Google verifies Farnsworth and once the subscription is offered, the sign-in for each way, and the signing-in
/// screen with "Google says Access blocked?" opened. A picture, not a check: it runs only when `FW_RENDER_DIR`
/// asks for one.
@MainActor
final class SignInWaysRender: XCTestCase {
    private func shot<V: View>(_ caption: String, _ view: V) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(caption).font(.system(size: 15, weight: .semibold))
            view
                .frame(width: 640).windowHeightFloor(440)
                .fixedSize(horizontal: false, vertical: true)
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.secondary.opacity(0.35)))
        }
    }

    /// The client step as someone signing in again through their own project finds it (`SessionModel.firstWelcome`).
    private func filledIn(_ reader: any GoogleClientReading) -> OwnClientStepModel {
        let step = OwnClientStepModel(reader: reader, startOn: true)
        step.clientID = "1234567890-example.apps.googleusercontent.com"
        step.clientSecret = "GOCSPX-example-secret"
        return step
    }

    func testRenderTheTwoWays() throws {
        guard let out = ProcessInfo.processInfo.environment["FW_RENDER_DIR"] else {
            throw XCTSkip("a picture only: set FW_RENDER_DIR")
        }
        let reader = OwnClientStepModelTests.FakeReader(hasBuiltInClient: true)
        let all = Set(GoogleService.allCases)
        for (name, palette, look) in [("light", Palette.light, NSAppearance.Name.aqua), ("dark", Palette.dark, .darkAqua)] {
            let dark = name == "dark"
            let grid = VStack(alignment: .leading, spacing: 32) {
                HStack(alignment: .top, spacing: 32) {
                    shot("1. The choice, during the closed beta (not offered)",
                         SignInWayView(offer: .closedBeta, state: .none(trialUsed: false), choose: { _ in }))
                    shot("1. The choice, once the subscription is offered",
                         SignInWayView(offer: .onSale, state: .none(trialUsed: false), choose: { _ in }))
                }
                HStack(alignment: .top, spacing: 32) {
                    shot("1. Once on sale, on a subscribed Mac (adding an account)",
                         SignInWayView(offer: .onSale, state: .subscribed(through: Date().addingTimeInterval(200 * 86_400)),
                                       choose: { _ in }))
                    shot("1. Before Farnsworth's server first answers (offline)",
                         SignInWayView(offer: .unknown, state: .none(trialUsed: false), choose: { _ in }))
                }
                HStack(alignment: .top, spacing: 32) {
                    shot("2. Let us do it: sign in through Farnsworth",
                         OnboardingView(initial: all, ownClient: OwnClientStepModel(reader: reader), way: .ours,
                                        back: {}) { _, _ in })
                    shot("2. Run it yourself: your own Google Cloud project",
                         OnboardingView(initial: all, ownClient: OwnClientStepModel(reader: reader, startOn: true),
                                        way: .own, back: {}) { _, _ in })
                }
                HStack(alignment: .top, spacing: 32) {
                    shot("3. Signing in through Farnsworth, \"Google says Access blocked?\" opened",
                         SigningInView(showsRefusal: true, revealed: true) {})
                    shot("3. Signing in through Farnsworth, before it is opened",
                         SigningInView(showsRefusal: true) {})
                }
                HStack(alignment: .top, spacing: 32) {
                    shot("4. Signing in again through your own project: the client filled back in, the secret hidden",
                         OnboardingView(initial: all, ownClient: filledIn(reader), way: .own, back: nil,
                                        returning: .account("nell@example.com")) { _, _ in })
                    shot("4. Signing in again through Farnsworth",
                         OnboardingView(initial: all, ownClient: OwnClientStepModel(reader: reader), way: .ours,
                                        returning: .account("nell@example.com")) { _, _ in })
                }
            }
            .padding(32)
            .background(Color(nsColor: .windowBackgroundColor))
            .environment(\.palette, palette)
            .environment(\.colorScheme, dark ? .dark : .light)
            let host = NSHostingView(rootView: grid)
            host.appearance = NSAppearance(named: look)
            host.frame = NSRect(origin: .zero, size: host.fittingSize)
            host.layoutSubtreeIfNeeded()
            let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            try XCTUnwrap(rep.representation(using: .png, properties: [:]))
                .write(to: URL(fileURLWithPath: out).appendingPathComponent("sign-in-ways-\(name).png"))
        }
    }
}
