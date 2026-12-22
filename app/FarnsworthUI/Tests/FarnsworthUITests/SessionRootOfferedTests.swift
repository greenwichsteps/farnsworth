import XCTest
import SwiftUI
import AppKit
import MailStore
@testable import FarnsworthUI

/// `SessionRootView` hands the relay's `offered` (kept by `SubscriptionModel`) to the welcome screen's paid card
/// and to the signing-in screen's refusal, and takes false when the window has no subscription model (a build with
/// no client of ours has none). A headless view builds no accessibility tree, so this compares what is drawn: the
/// root as the window shows it, against each screen drawn directly with the value it should have received
/// (final review, 2026-12-11: nothing tested the root's half of this).
@MainActor
final class SessionRootOfferedTests: XCTestCase {
    private let suite = "SessionRootOfferedTests"
    private lazy var defaults = UserDefaults(suiteName: suite)!

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suite)
    }

    private struct NoToken: TokenStore {
        func load() -> String? { nil }
        func save(_ token: String?) {}
    }

    /// The model as a launch finds it: `offered` is what the relay last said, kept in defaults. It never asks the
    /// relay here (nothing calls `refresh`), and its transport would fail if anything did.
    private func subscription(offered: Bool?) -> SubscriptionModel {
        if let offered {
            defaults.set(offered, forKey: SubscriptionModel.offeredKey)
        } else {
            defaults.removeObject(forKey: SubscriptionModel.offeredKey)
        }
        let client = EntitlementClient(base: URL(string: "https://relay.example")!) { _ in throw URLError(.notConnectedToInternet) }
        return SubscriptionModel(client: client, store: NoToken(), deviceId: { nil }, model: "Mac16,12", defaults: defaults)
    }

    private func pixels<V: View>(_ view: V) throws -> Data {
        let size = NSSize(width: 600, height: 620)
        let host = NSHostingView(rootView: view.frame(width: size.width, height: size.height))
        host.appearance = NSAppearance(named: .aqua)
        host.frame = NSRect(origin: .zero, size: size)
        host.layoutSubtreeIfNeeded()
        let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        return try XCTUnwrap(rep.representation(using: .png, properties: [:]))
    }

    /// The root in the window's light appearance, with or without a subscription model.
    private func root(_ session: SessionModel, _ subscription: SubscriptionModel?) throws -> Data {
        if let subscription { return try pixels(SessionRootView(session: session).environment(subscription)) }
        return try pixels(SessionRootView(session: session))
    }

    private func direct<V: View>(_ view: V) throws -> Data {
        try pixels(view.environment(\.palette, .light))
    }

    func testTheChoiceShowsThePaidCardTheRelayOffers() async throws {
        let session = SessionModel(store: try MailStore(), auth: SignInWelcomeTests.Auth(), sync: NoSync(), flush: NoFlush(),
                                   accounts: SignInWelcomeTests.Accounts())
        await session.start()
        XCTAssertEqual(session.welcome, .choice)

        let none = SubscriptionState.none(trialUsed: false)
        let offeredCard = try direct(SignInWayView(offer: .onSale, state: none) { _ in })
        let notOfferedCard = try direct(SignInWayView(offer: .closedBeta, state: none) { _ in })
        XCTAssertNotEqual(offeredCard, notOfferedCard, "the two cards draw alike, so this comparison proves nothing")

        XCTAssertEqual(try root(session, subscription(offered: true)), offeredCard)
        XCTAssertEqual(try root(session, subscription(offered: false)), notOfferedCard)
        // Before the relay has ever answered, or with no subscription model: only what is true either way.
        let unknownCard = try direct(SignInWayView(offer: .unknown, state: none) { _ in })
        XCTAssertNotEqual(unknownCard, notOfferedCard)
        XCTAssertEqual(try root(session, subscription(offered: nil)), unknownCard)
        XCTAssertEqual(try root(session, nil), unknownCard, "no subscription model: nothing is offered")
    }

    func testTheSigningInScreenOffersTheRefusalOnlyWhileTheSubscriptionIsNot() async throws {
        let session = SessionModel(store: try MailStore(), auth: SessionModelTests.HangingAuth(), sync: NoSync(),
                                   flush: NoFlush())
        await session.start()
        let signing = Task { await session.signIn(services: Set(GoogleService.allCases), client: nil) }
        let deadline = Date().addingTimeInterval(10)
        while !session.signsInThroughOurs && Date() < deadline { try? await Task.sleep(for: .milliseconds(1)) }
        guard case .signingIn = session.phase else { return XCTFail("expected signingIn, got \(session.phase)") }

        let withRefusal = try direct(SigningInView(showsRefusal: true) {})
        let without = try direct(SigningInView(showsRefusal: false) {})
        XCTAssertNotEqual(withRefusal, without, "the refusal's prompt draws nothing, so this comparison proves nothing")
        XCTAssertEqual(try direct(SigningInView(showsRefusal: true) {}), withRefusal, "the screen does not draw alike twice")

        XCTAssertEqual(try root(session, subscription(offered: false)), withRefusal)
        XCTAssertEqual(try root(session, subscription(offered: true)), without, "once offered, ours has no invite list")
        XCTAssertEqual(try root(session, nil), withRefusal, "no subscription model: nothing is offered")

        session.cancelSignIn()
        await signing.value
    }
}
