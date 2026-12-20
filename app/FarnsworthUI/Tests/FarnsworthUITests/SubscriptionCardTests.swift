import XCTest
import SwiftUI
import MailStore
@testable import FarnsworthUI

/// Subscription plan, Task 12, redesigned 2026-12-10 (founder): a panel that
/// fills the reading pane with one centered card offering the trial (or, once the trial was used, the
/// subscription), only where a subscription can matter. Every conversation opens to it until its X is clicked.
@MainActor
final class SubscriptionCardTests: XCTestCase {
    private let a = MailTarget.thread("t1")
    private let b = MailTarget.thread("t2")

    private func shown(state: SubscriptionState = .none(trialUsed: false), builtIn: Bool = true, onOurs: Bool = true,
                       dismissedFor: MailTarget?? = nil, current: MailTarget? = nil, offered: Bool = true) -> Bool {
        SubscriptionCard.isShown(state: state, hasBuiltInClient: builtIn, anyAccountOnOurClient: onOurs, offered: offered,
                                 dismissedFor: dismissedFor, current: current)
    }

    func testShownWithNoEntitlementOurClientAndAnAccountOnIt() {
        XCTAssertTrue(shown())
        XCTAssertTrue(shown(state: .none(trialUsed: true)))
    }

    func testNeverWhileTheRelayDoesNotOfferTheSubscription() {
        XCTAssertFalse(shown(offered: false))
        XCTAssertFalse(shown(state: .none(trialUsed: true), offered: false))
    }

    func testNeverWhenEveryAccountUsesItsOwnClient() { XCTAssertFalse(shown(onOurs: false)) }
    func testNeverInABuildWithoutOurClient() { XCTAssertFalse(shown(builtIn: false)) }

    func testNeverWithATrialOrASubscription() {
        let later = Date(timeIntervalSinceNow: 86_400)
        XCTAssertFalse(shown(state: .trial(daysLeft: 3, through: later)))
        XCTAssertFalse(shown(state: .subscribed(through: later)))
    }

    func testClosedHidesItOnThatScreenOnly() {
        XCTAssertFalse(shown(dismissedFor: .some(a), current: a))
        XCTAssertTrue(shown(dismissedFor: .some(a), current: b), "another conversation shows it again")
        XCTAssertTrue(shown(dismissedFor: .some(a), current: nil), "so does the empty pane")
        XCTAssertFalse(shown(dismissedFor: .some(nil), current: nil), "closed on the empty pane")
        XCTAssertTrue(shown(dismissedFor: .some(nil), current: a))
    }

    func testCopy() {
        XCTAssertEqual(SubscriptionCard.trialTitle, "Try Farnsworth free for 14 days")
        // The founder's words (2026-12-10).
        XCTAssertEqual(SubscriptionCard.trialBody, "No credit card needed.")
        XCTAssertEqual(SubscriptionCard.subscribeTitle, "Subscribe to Farnsworth")
        XCTAssertEqual(SubscriptionCard.subscribeBody, "One subscription works on up to 3 devices.")
        XCTAssertEqual(SubscriptionCard.startTrial, "Start 14-day Trial")
        XCTAssertEqual(SubscriptionCard.subscribe, "Subscribe ($12 a year)")
        XCTAssertEqual(SubscriptionCard.alreadySubscribed, "Already subscribed?")
        XCTAssertEqual(SubscriptionCard.signIn, "Sign in to Farnsworth")
        XCTAssertEqual(SubscriptionCard.closeHelp, "Hide until you open another conversation")
        for s in [SubscriptionCard.trialTitle, SubscriptionCard.trialBody, SubscriptionCard.subscribeTitle,
                  SubscriptionCard.subscribeBody, SubscriptionCard.startTrial, SubscriptionCard.subscribe,
                  SubscriptionCard.alreadySubscribed, SubscriptionCard.signIn, SubscriptionCard.closeHelp] {
            XCTAssertFalse(s.contains("\u{2014}"))
        }
    }

    func testTheCardKeepsToItsMaximumWidth() {
        XCTAssertEqual(SubscriptionCard.cardMaxWidth, 440)
    }

    private static let narrow = CGSize(width: MailboxColumns.detailMin, height: 620)
    private static let wide = CGSize(width: 700, height: 700)

    /// Renders the panel in a pane of `size`, with `slack` points of empty room to its right. FW_ICON (a PNG
    /// path) stands in for the app icon, which a test process does not have.
    private func render(trialUsed: Bool, dark: Bool, size: CGSize, slack: CGFloat = 0,
                        failure: Bool = false) throws -> (NSBitmapImageRep, NSView) {
        let icon = ProcessInfo.processInfo.environment["FW_ICON"].flatMap(NSImage.init(contentsOfFile:))
        let panel = SubscriptionCard.Panel(trialUsed: trialUsed,
                                           failureLine: failure ? SubscriptionSettingsPane.failureLine : nil,
                                           icon: icon, onPrimary: {}, onSignIn: {}, onDismiss: {})
            .environment(\.palette, dark ? Palette.dark : Palette.light)
        let framed = HStack(spacing: 0) { panel.frame(width: size.width, height: size.height); Spacer(minLength: 0) }
            .frame(width: size.width + slack, height: size.height, alignment: .leading)
        let host = NSHostingView(rootView: framed)
        host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        host.frame = NSRect(x: 0, y: 0, width: size.width + slack, height: size.height)
        host.layoutSubtreeIfNeeded()
        let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        return (rep, host)
    }

    /// It covers the pane: every edge pixel is opaque, so nothing of the conversation shows around the card.
    func testThePanelPaintsItsWholePaneOpaquely() throws {
        for dark in [false, true] {
            for size in [Self.narrow, Self.wide] {
                let (rep, _) = try render(trialUsed: false, dark: dark, size: size)
                let w = rep.pixelsWide, h = rep.pixelsHigh
                for (x, y) in [(0, 0), (w - 1, 0), (0, h - 1), (w - 1, h - 1), (w / 2, 0), (w / 2, h - 1),
                               (0, h / 2), (w - 1, h / 2)] {
                    let alpha = rep.colorAt(x: x, y: y)?.alphaComponent ?? 0
                    XCTAssertEqual(alpha, 1, accuracy: 0.01, "see-through at (\(x),\(y)), dark \(dark), \(size)")
                }
            }
        }
    }

    /// Both forms, light and dark, at the narrowest pane and a wide one: nothing draws past the pane, and the
    /// card fits the pane's height (it wraps rather than running off). Writes PNGs when FW_RENDER_DIR is set.
    func testBothFormsFitTheNarrowestAndAWidePaneInLightAndDark() throws {
        let slack: CGFloat = 300
        for trialUsed in [false, true] {
            for dark in [false, true] {
                for (label, size) in [("narrow", Self.narrow), ("wide", Self.wide)] {
                    let (rep, host) = try render(trialUsed: trialUsed, dark: dark, size: size, slack: slack,
                                                 failure: trialUsed)
                    let from = Int((size.width + 1) * CGFloat(rep.pixelsWide) / host.bounds.width)
                    var ink = 0
                    for y in 0 ..< rep.pixelsHigh {
                        for x in from ..< rep.pixelsWide where (rep.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.02 {
                            ink += 1
                        }
                    }
                    XCTAssertEqual(ink, 0, "draws past a \(size.width) pt pane (dark \(dark), trialUsed \(trialUsed))")
                    let cardWidth = min(size.width - 2 * SubscriptionCard.margin, SubscriptionCard.cardMaxWidth)
                    let card = NSHostingView(rootView: SubscriptionCard.Card(
                        trialUsed: trialUsed, failureLine: trialUsed ? SubscriptionSettingsPane.failureLine : nil,
                        icon: nil, onPrimary: {}, onSignIn: {}, onDismiss: {})
                        .frame(width: cardWidth))
                    XCTAssertLessThanOrEqual(card.fittingSize.height, size.height - 2 * SubscriptionCard.margin,
                                             "the card is taller than a \(size) pane (trialUsed \(trialUsed))")
                    if let out = ProcessInfo.processInfo.environment["FW_RENDER_DIR"] {
                        let (shot, _) = try render(trialUsed: trialUsed, dark: dark, size: size)
                        if let png = shot.representation(using: .png, properties: [:]) {
                            let name = "trial-panel-\(trialUsed ? "subscribe" : "trial")-\(label)-\(dark ? "dark" : "light").png"
                            try png.write(to: URL(fileURLWithPath: out).appendingPathComponent(name))
                        }
                    }
                }
            }
        }
    }

    /// The panel REPLACES the pane's content rather than sitting over it: an overlay above the email's web
    /// view could still pass it clicks, scrolls and the text cursor. Checked in ReadingPaneView's source, since a
    /// headless pane cannot be built without a live session.
    func testTheReadingPaneShowsThePanelInsteadOfTheConversation() throws {
        let source = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/FarnsworthUI/Views/ReadingPaneView.swift")
        let text = try String(contentsOf: source, encoding: .utf8)
        XCTAssertTrue(text.contains("SubscriptionGate(coordinator: coordinator) {"), "the pane's content is not gated")
        XCTAssertFalse(text.contains("SubscriptionCard(coordinator:"), "the old strip is still stacked on the pane")
    }

    // MARK: Fix round 1

    private struct OwnClientFlip: AccountManaging {
        let own: Flag
        final class Flag: @unchecked Sendable { var on = false }
        func addAccount(services: Set<GoogleService>) async throws -> String { "" }
        func removeAccount(id: String) async throws {}
        func reauthorize(id: String) async throws {}
        func connect(id: String, services: Set<GoogleService>) async throws {}
        func connectIdentity(id: String) async throws {}
        func usesOwnClient(id: String) async -> Bool { own.on }
    }

    /// Moving an account to its own client keeps its id, so the card's check must key on something else.
    func testAClientSwitchChangesWhatTheCoordinatorReportsAndBumpsTheRevision() async throws {
        let store = try MailStore()
        try await store.upsertAccount(Account(id: "a1", email: "a1@x.example", sortIndex: 0))
        let flag = OwnClientFlip.Flag()
        let c = MailboxCoordinator(store: store, accounts: OwnClientFlip(own: flag), scopeDefaults: .transient())
        await c.start()
        let before = c.accountsRevision
        let onOurs = await c.anyAccountOnOurClient()
        XCTAssertTrue(onOurs)
        flag.on = true
        await c.accountSettingsChanged()
        XCTAssertNotEqual(c.accountsRevision, before)
        let after = await c.anyAccountOnOurClient()
        XCTAssertFalse(after)
    }

    func testSettingsTabsHaveDistinctTagsAndSubscriptionFallsBackToGeneral() {
        XCTAssertEqual(Set(SettingsTab.allCases.map(\.rawValue)).count, SettingsTab.allCases.count)
        let all = Set(SettingsTab.allCases)
        XCTAssertEqual(SettingsTab.effective(.subscription, available: all), .subscription)
        XCTAssertEqual(SettingsTab.effective(.subscription, available: all.subtracting([.subscription])), .general)
        XCTAssertEqual(SettingsTab.effective(.labels, available: [.general]), .general)
        XCTAssertEqual(SettingsTab.effective(nil, available: all), .general,
                       "Settings opens on General; Subscription only when something asks for it")
        XCTAssertEqual(SettingsTab.effective(nil, available: [.general, .accounts]), .general)
    }

    /// Founder, 2026-12-09: Subscription right of General. `SettingsView` declares its tabs in `allCases`'s order,
    /// checked in its source (a headless TabView cannot be asked for its order).
    func testTheTabsAreInTheFoundersOrderAndSettingsViewDeclaresThemSo() throws {
        let order: [SettingsTab] = [.general, .subscription, .accounts, .notifications, .viewing, .signatures,
                                    .labels, .filters]
        XCTAssertEqual(SettingsTab.allCases, order)
        let source = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/FarnsworthUI/Views/SettingsView.swift")
        let text = try String(contentsOf: source, encoding: .utf8)
        let tags = text.split(separator: "\n").compactMap { line -> SettingsTab? in
            guard let range = line.range(of: #"\.tag\(SettingsTab\.(\w+)\)"#, options: .regularExpression) else {
                return nil
            }
            let name = line[range].dropFirst(".tag(SettingsTab.".count).dropLast()
            return SettingsTab(rawValue: String(name))
        }
        XCTAssertEqual(tags, order)
    }

    func testTheCardAsksSettingsForTheSubscriptionTab() {
        let nav = SettingsNavigation()
        nav.show(.viewing)
        XCTAssertEqual(nav.requested, .viewing)
        SubscriptionCard.pointSettingsAtSubscription(nav)
        XCTAssertEqual(nav.requested, .subscription)
    }
}
