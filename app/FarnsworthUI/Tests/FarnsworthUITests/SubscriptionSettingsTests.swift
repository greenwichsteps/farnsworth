import XCTest
import SwiftUI
@testable import FarnsworthUI

/// Subscription plan, Task 11, and the 2026-12-09 redesign: Settings > Subscription. The copy per state from a
/// fake model, who gets the tab, and (in `SubscriptionSettingsGalleryRender`) that every state fits the tab and
/// draws.
@MainActor
final class SubscriptionSettingsTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let enUS = Locale(identifier: "en_US")

    func testTheCopyIsTheBriefsAndHasNoEmDash() {
        typealias P = SubscriptionSettingsPane
        let all = [P.noneLine, P.trialEndedLine, P.startTrial, P.subscribe, P.subscribeShort, P.alreadySubscribed,
                   P.signInButton, P.manage, P.sendLink, P.emailSentLine, P.signInSubmit, P.newestEmailLine,
                   P.remove, P.failureLine, P.tooManyMacsLine, P.thisMac, P.cancel, P.chooseTitle, P.useThisOne,
                   P.currentSubscriptionLine, P.noMacsYet, P.freeLine, P.compLine, P.macsTitle, P.perksTitle,
                   P.perkNotificationsTitle, P.perkNotificationsLine, P.perkMacsTitle, P.perkMacsLine,
                   P.farnsworth] + [P.Pill.subscribed, .free, .trial].map(\.title)
        for text in all { XCTAssertFalse(text.contains("\u{2014}"), text) }
        XCTAssertEqual(P.noneLine, "Notifications while closed, on up to 3 Macs. $12 a year.")
        XCTAssertEqual(P.trialEndedLine, "Your free trial has ended.")
        XCTAssertEqual(P.startTrial, "Start 14-day Trial")
        XCTAssertEqual(P.subscribe, "Subscribe ($12 a year)")
        XCTAssertEqual(P.subscribeShort, "Subscribe")
        XCTAssertEqual(P.alreadySubscribed, "Already subscribed?")
        XCTAssertEqual(P.signInButton, "Sign in to Farnsworth")
        XCTAssertEqual(P.manage, "Manage Subscription\u{2026}")
        XCTAssertEqual(P.sendLink, "Send Link")
        XCTAssertEqual(P.emailSentLine, "Check your email. Open the link on this Mac, or type the code:")
        XCTAssertEqual(P.signInSubmit, "Sign In")
        XCTAssertEqual(P.newestEmailLine, "Use the newest email if you asked more than once.")
        XCTAssertEqual(P.remove, "Remove")
        XCTAssertEqual(P.failureLine, "Could not reach Farnsworth. Try again in a moment.")
        XCTAssertEqual(P.tooManyMacsLine, "This subscription is on 3 Macs already. Remove one to use it here.")
        XCTAssertEqual(P.thisMac, "This Mac")
        XCTAssertEqual(P.cancel, "Cancel")
        XCTAssertEqual(P.chooseTitle, "Which subscription should this Mac use?")
        XCTAssertEqual(P.useThisOne, "Use This One")
        XCTAssertEqual(P.currentSubscriptionLine, "This Mac's current subscription")
        XCTAssertEqual(P.compLine, "Free, with no end date.")
        XCTAssertEqual(P.macsTitle, "Macs")
        XCTAssertEqual(P.perksTitle, "What a subscription adds")
        XCTAssertEqual(P.perkNotificationsTitle, "New mail notifications when Farnsworth is closed")
        XCTAssertEqual(P.perkNotificationsLine, "Delivered through our relay, even after you close the app.")
        XCTAssertEqual(P.perkMacsTitle, "Up to 3 Macs")
        XCTAssertEqual(P.perkMacsLine, "Sign in on another Mac with your email.")
        XCTAssertEqual([P.Pill.subscribed, .free, .trial].map(\.title), ["Subscribed", "Free", "Trial"])
    }

    /// Item 13: each option says when it is paid through (or Free) and which Macs are on it.
    func testAnOptionSaysThroughWhenAndItsMacs() {
        let paid = SubscriptionOption(id: "s1", through: now, comp: false, macs: ["MacBook Air", "Mac mini"],
                                      current: true)
        let comp = SubscriptionOption(id: "s2", through: SubscriptionSettingsPane.compThrough, comp: true, macs: [],
                                      current: false)
        typealias P = SubscriptionSettingsPane
        XCTAssertEqual(P.optionTitle(paid, calendar: utc, locale: enUS), "Subscribed through January 15, 2027")
        XCTAssertEqual(P.optionTitle(comp), "Free")
        XCTAssertEqual(P.optionMacs(paid), "MacBook Air, Mac mini")
        XCTAssertEqual(P.optionMacs(comp), "No Macs yet")
    }

    func testTheTrialLineIsSingularForOneDay() {
        XCTAssertEqual(SubscriptionSettingsPane.trialLine(daysLeft: 9), "9 days left in your free trial.")
        XCTAssertEqual(SubscriptionSettingsPane.trialLine(daysLeft: 1), "1 day left in your free trial.")
    }

    /// The bar under the trial's line fills with the days used of 14, and never runs outside 0 to 1.
    func testTheTrialBarIsTheDaysUsedOfFourteen() {
        typealias P = SubscriptionSettingsPane
        XCTAssertEqual(P.trialProgress(daysLeft: 14), 0)
        XCTAssertEqual(P.trialProgress(daysLeft: 7), 0.5)
        XCTAssertEqual(P.trialProgress(daysLeft: 1), 13.0 / 14.0, accuracy: 0.0001)
        XCTAssertEqual(P.trialProgress(daysLeft: 20), 0)
        XCTAssertEqual(P.trialProgress(daysLeft: -1), 1)
    }

    /// The primary button's white text reads at 4.5:1 or better in both appearances: the accent in light, the
    /// mockup's darker indigo in dark (white on the dark accent #8285F2 is about 3:1).
    func testThePrimaryButtonsFillsAreReadableUnderWhite() {
        typealias P = SubscriptionSettingsPane
        XCTAssertEqual(P.primaryFill(dark: false), .hex("#3B3BD9"))
        XCTAssertEqual(P.primaryFill(dark: true), .hex("#5B5DE6"))
        let white = DSColor.hex("#FFFFFF")
        for dark in [false, true] {
            let ratio = LabelColor.contrast(P.primaryFill(dark: dark), white)
            XCTAssertGreaterThanOrEqual(ratio, 4.5, "dark=\(dark): \(ratio)")
        }
        XCTAssertLessThan(LabelColor.contrast(Palette.dark.accent, white), 4.5,
                          "the dark accent itself is too light for white text, which is why dark has its own fill")
    }

    func testTheSubscribedLineUsesALongDate() {
        let line = SubscriptionSettingsPane.subscribedLine(through: now, calendar: utc, locale: enUS)
        XCTAssertEqual(line, "Subscribed through January 15, 2027.")
    }

    /// The relay's `through` runs 3 days past what was paid (its renewal grace): the line names the paid-through
    /// day when the relay sends one, and the entitlement's `through` only when it does not (an older relay).
    func testTheSubscribedLineNamesThePaidThroughDayAndFallsBackToThrough() {
        typealias P = SubscriptionSettingsPane
        let through = now.addingTimeInterval(3 * 86_400)
        let paid = P.layout(for: .subscribed(through: through), paidThrough: now, offer: .onSale, calendar: utc, locale: enUS)
        XCTAssertEqual(paid.description, "Subscribed through January 15, 2027.")
        let older = P.layout(for: .subscribed(through: through), paidThrough: nil, offer: .onSale, calendar: utc, locale: enUS)
        XCTAssertEqual(older.description, "Subscribed through January 18, 2027.")
        let comp = P.layout(for: .subscribed(through: P.compThrough), paidThrough: now, offer: .onSale, calendar: utc, locale: enUS)
        XCTAssertEqual(comp.description, P.compLine, "a comp subscription has no date, whatever is stored")
    }

    func testAMacRowSaysWhenItWasLastSeen() {
        typealias P = SubscriptionSettingsPane
        let mac = MacEntry(id: "h1", model: "Mac mini", lastSeen: now.addingTimeInterval(-3 * 86_400))
        XCTAssertEqual(P.lastSeenLine(mac, now: now, locale: enUS), "Last seen 3 days ago")
        let fresh = MacEntry(id: "h1", model: "Mac mini", lastSeen: now.addingTimeInterval(-20))
        XCTAssertEqual(P.lastSeenLine(fresh, now: now, locale: enUS), "Last seen just now")
        let hours = MacEntry(id: "h1", model: "Mac mini", lastSeen: now.addingTimeInterval(-2 * 3_600))
        XCTAssertEqual(P.lastSeenLine(hours, now: now, locale: enUS), "Last seen 2 hours ago")
        XCTAssertEqual(P.macCount(1), "1 of 3")
    }

    func testAMacsSymbolFollowsItsModelName() {
        typealias P = SubscriptionSettingsPane
        let all: (String) -> Bool = { _ in true }
        XCTAssertEqual(P.macSymbol(for: "Mac mini (2024)", available: all), "macmini")
        XCTAssertEqual(P.macSymbol(for: "Macmini9,1", available: all), "macmini")
        XCTAssertEqual(P.macSymbol(for: "MacBook Air (13-inch, M4, 2025)", available: all), "laptopcomputer")
        XCTAssertEqual(P.macSymbol(for: "MacBookPro18,3", available: all), "laptopcomputer")
        XCTAssertEqual(P.macSymbol(for: "iMac (24-inch, 2024)", available: all), "desktopcomputer")
        XCTAssertEqual(P.macSymbol(for: "Mac Studio (2025)", available: all), "macstudio")
        XCTAssertEqual(P.macSymbol(for: "Mac Studio (2025)", available: { _ in false }), "desktopcomputer",
                       "a macOS without the symbol draws a desktop")
        XCTAssertEqual(P.macSymbol(for: "Mac16,12", available: all), "desktopcomputer")
    }

    func testWhileTheRelayDoesNotOfferItNothingIsSoldAndSettingsSaysWhy() {
        typealias P = SubscriptionSettingsPane
        XCTAssertEqual(P.freeInBetaTitle, "Free during the closed beta")
        XCTAssertEqual(P.freeInBetaLine, "The $12 version is free during the closed beta. Until the beta ends, Google signs you out once a week.")
        for used in [false, true] {
            let l = P.layout(for: .none(trialUsed: used), offer: .closedBeta)
            XCTAssertEqual(l.title, P.freeInBetaTitle)
            XCTAssertEqual(l.description, P.freeInBetaLine)
            XCTAssertEqual(l.buttons, [], "no trial, no Subscribe")
            XCTAssertNil(l.primary)
            XCTAssertTrue(l.offersSignIn, "someone subscribed on another Mac can still sign in")
        }
        XCTAssertEqual(P.layout(for: .none(trialUsed: false), offer: .onSale).title, "Farnsworth")
        // A subscription is shown as it always was.
        let sub = P.layout(for: .subscribed(through: now), offer: .closedBeta, calendar: utc, locale: enUS)
        XCTAssertEqual(sub, P.layout(for: .subscribed(through: now), offer: .onSale, calendar: utc, locale: enUS))
        XCTAssertEqual(sub.buttons, [.manage])
        // A Mac on a trial sells nothing either (final review, 2026-12-11): the same free panel, no countdown,
        // no Subscribe, since nothing happens when that trial ends while notifications are not held back.
        let trial = P.layout(for: .trial(daysLeft: 3, through: now), offer: .closedBeta)
        XCTAssertEqual(trial.title, P.freeInBetaTitle)
        XCTAssertEqual(trial.description, P.freeInBetaLine)
        XCTAssertEqual(trial.buttons, [])
        XCTAssertNil(trial.primary)
        XCTAssertNil(trial.trialProgress)
        XCTAssertNil(trial.pill)
        XCTAssertEqual(P.layout(for: .trial(daysLeft: 3, through: now), offer: .onSale).buttons, [.subscribe])
    }

    /// Founder, 2026-12-12: before the relay has ever answered (a first launch offline), the pane sells nothing,
    /// claims no closed beta, and says why; it fills in once the relay answers (it keeps asking while open).
    func testBeforeTheRelayAnswersThePaneSaysSoAndSellsNothing() {
        typealias P = SubscriptionSettingsPane
        XCTAssertEqual(P.unreachedLine, "Couldn't reach Farnsworth's server. Check your connection.")
        for state in [SubscriptionState.none(trialUsed: false), .none(trialUsed: true), .trial(daysLeft: 3, through: now)] {
            let l = P.layout(for: state, offer: .unknown)
            XCTAssertEqual(l.title, "Farnsworth")
            XCTAssertEqual(l.description, P.unreachedLine)
            XCTAssertEqual(l.buttons, [])
            XCTAssertNil(l.primary)
            XCTAssertNil(l.pill)
            XCTAssertNil(l.trialProgress)
            XCTAssertFalse(l.offersSignIn, "signing in needs the server too")
        }
        // A subscription already on this Mac shows as it always did.
        XCTAssertEqual(P.layout(for: .subscribed(through: now), offer: .unknown, calendar: utc, locale: enUS),
                       P.layout(for: .subscribed(through: now), offer: .onSale, calendar: utc, locale: enUS))
    }

    func testThePaneKeepsAskingTheRelayWhileItShows() throws {
        let model = FakeSubscription(state: .none(trialUsed: false), offer: .unknown)
        let host = NSHostingView(rootView: SubscriptionSettingsPane(model: model).frame(width: 680, height: 700))
        host.frame = NSRect(x: 0, y: 0, width: 680, height: 700)
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        XCTAssertEqual(model.calls, ["keep asking"])
        window.contentView = nil
    }

    func testWhatEachStateShows() {
        typealias P = SubscriptionSettingsPane
        let none = P.layout(for: .none(trialUsed: false), offer: .onSale)
        XCTAssertNil(none.pill)
        XCTAssertEqual(none.description, P.noneLine)
        XCTAssertEqual(none.buttons, [.startTrial, .subscribe])
        XCTAssertEqual(none.primary, .startTrial)
        XCTAssertEqual(P.title(.subscribe, in: none), "Subscribe", "the line beside it gives the price")
        XCTAssertNil(none.trialProgress)
        XCTAssertTrue(none.offersSignIn)
        XCTAssertFalse(none.listsMacs)

        let used = P.layout(for: .none(trialUsed: true), offer: .onSale)
        XCTAssertNil(used.pill)
        XCTAssertEqual(used.description, "Your free trial has ended.")
        XCTAssertEqual(used.buttons, [.subscribe], "the trial button hides once the trial was used")
        XCTAssertEqual(used.primary, .subscribe)
        XCTAssertEqual(P.title(.subscribe, in: used), "Subscribe ($12 a year)")
        XCTAssertTrue(used.offersSignIn)

        let trial = P.layout(for: .trial(daysLeft: 1, through: now), offer: .onSale)
        XCTAssertEqual(trial.pill, .trial)
        XCTAssertEqual(trial.description, "1 day left in your free trial.")
        XCTAssertEqual(trial.trialProgress ?? 0, 13.0 / 14.0, accuracy: 0.0001)
        XCTAssertEqual(trial.buttons, [.subscribe])
        XCTAssertEqual(trial.primary, .subscribe)
        XCTAssertEqual(P.title(.subscribe, in: trial), "Subscribe ($12 a year)")
        XCTAssertTrue(trial.offersSignIn)
        XCTAssertFalse(trial.listsMacs)

        let sub = P.layout(for: .subscribed(through: now), offer: .onSale, calendar: utc, locale: enUS)
        XCTAssertEqual(sub.pill, .subscribed)
        XCTAssertEqual(sub.description, "Subscribed through January 15, 2027.")
        XCTAssertEqual(sub.buttons, [.manage])
        XCTAssertNil(sub.primary)
        XCTAssertEqual(P.title(.manage, in: sub), "Manage Subscription\u{2026}")
        XCTAssertFalse(sub.offersSignIn)
        XCTAssertTrue(sub.listsMacs)
    }

    /// Final review: the sign-in section shows whenever a sign-in is under way or ended in a message, even where
    /// the layout does not offer sign-in (a link opened on a subscribed Mac) and nobody clicked "Sign in".
    func testTheSignInSectionShowsWheneverASignInStepIsUnderWay() {
        let none = SubscriptionSettingsPane.layout(for: .none(trialUsed: false), offer: .onSale)
        let sub = SubscriptionSettingsPane.layout(for: .subscribed(through: now), offer: .onSale)
        typealias P = SubscriptionSettingsPane
        XCTAssertFalse(P.showsSignInSection(layout: none, step: .idle, asked: false))
        XCTAssertTrue(P.showsSignInSection(layout: none, step: .idle, asked: true))
        XCTAssertFalse(P.showsSignInSection(layout: sub, step: .idle, asked: true))
        for step: SubscriptionModel.SignInStep in [.emailSent, .failed("x"), .tooManyMacs([]), .chooseSubscription([])] {
            XCTAssertTrue(P.showsSignInSection(layout: none, step: step, asked: false), "\(step)")
            XCTAssertTrue(P.showsSignInSection(layout: sub, step: step, asked: false), "\(step)")
        }
    }

    /// Final review, then the 2026-12-09 redesign: a tester's or the founder's comp subscription (through the 2100
    /// sentinel) says Free with no end date, and has nothing to manage.
    func testACompSubscriptionSaysFreeWithNoDateAndNoManage() {
        let comp = Date(timeIntervalSince1970: 4_102_444_800)
        let layout = SubscriptionSettingsPane.layout(for: .subscribed(through: comp), offer: .onSale)
        XCTAssertEqual(layout.pill, .free)
        XCTAssertEqual(layout.description, "Free, with no end date.")
        XCTAssertEqual(layout.buttons, [])
        XCTAssertNil(layout.primary)
        XCTAssertTrue(layout.listsMacs)
        let paid = SubscriptionSettingsPane.layout(for: .subscribed(through: comp.addingTimeInterval(-86_400)),
                                                   offer: .onSale, calendar: utc, locale: enUS)
        XCTAssertEqual(paid.buttons, [.manage])
        XCTAssertEqual(paid.pill, .subscribed)
    }

    /// Final review: "already subscribed" replaces the could-not-reach line; otherwise a failure shows that line.
    func testTheLineUnderTheButtons() {
        typealias P = SubscriptionSettingsPane
        XCTAssertNil(P.lineUnderButtons(notice: nil, failed: false))
        XCTAssertEqual(P.lineUnderButtons(notice: nil, failed: true), P.failureLine)
        XCTAssertEqual(P.lineUnderButtons(notice: "This Mac already has a subscription.", failed: true),
                       "This Mac already has a subscription.")
    }

    func testThePaneDrawsFromAFakeModel() {
        let fake = FakeSubscription(state: .trial(daysLeft: 4, through: now))
        let host = NSHostingView(rootView: SubscriptionSettingsPane(model: fake, now: now))
        host.frame = NSRect(x: 0, y: 0, width: SettingsView.width, height: 400)
        host.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(host.fittingSize.height, 50)
    }

    // MARK: The tab

    func testTheTabIsThereOnlyWithAModelInABuildWithOurClient() {
        let fake = FakeSubscription(state: .none(trialUsed: false))
        XCTAssertTrue(SettingsView.showsSubscriptionTab(model: fake, hasBuiltInClient: true))
        XCTAssertFalse(SettingsView.showsSubscriptionTab(model: fake, hasBuiltInClient: false),
                       "a build without our client has no subscription")
        XCTAssertFalse(SettingsView.showsSubscriptionTab(model: nil as (any SubscriptionPaneModel)?, hasBuiltInClient: true))
    }

    private var utc: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        return c
    }
}

/// A model the pane reads, without a relay.
@MainActor
@Observable
final class FakeSubscription: SubscriptionPaneModel {
    var state: SubscriptionState
    var paidThrough: Date?
    var macs: [MacEntry]
    var thisMacHandle: String?
    var signInStep: SubscriptionModel.SignInStep
    var lastActionFailed: Bool
    var subscribeNotice: String?
    var offer: SubscriptionOffer
    private(set) var calls: [String] = []

    init(state: SubscriptionState, paidThrough: Date? = nil, macs: [MacEntry] = [], thisMacHandle: String? = nil,
         signInStep: SubscriptionModel.SignInStep = .idle, lastActionFailed: Bool = false, offer: SubscriptionOffer = .onSale) {
        self.offer = offer
        self.state = state
        self.paidThrough = paidThrough
        self.macs = macs
        self.thisMacHandle = thisMacHandle
        self.signInStep = signInStep
        self.lastActionFailed = lastActionFailed
    }

    func refreshUntilAnswered() async { calls.append("keep asking") }
    func startTrial() async { calls.append("trial") }
    func requestSignIn(email: String) async { calls.append("link") }
    func enterCode(_ code: String) async { calls.append("code") }
    func removeMac(_ handle: String) async { calls.append("remove \(handle)") }
    func cancelSignIn() {
        calls.append("cancel")
        signInStep = .idle
    }
    func chooseSubscription(_ handle: String) async { calls.append("choose \(handle)") }
    func subscribeURL() async -> URL? { nil }
    func manageURL() async -> URL? { nil }
}
