import XCTest
import MailStore
@testable import FarnsworthUI

/// GRE-586: what Settings > Notifications says, and when Farnsworth asks for permission.
@MainActor
final class NotificationSettingsModelTests: XCTestCase {
    private final class FakePermission: NotificationPermission, @unchecked Sendable {
        var current: NotificationAccess
        var afterRequest: NotificationAccess
        private(set) var requests = 0
        init(_ current: NotificationAccess, afterRequest: NotificationAccess) {
            self.current = current; self.afterRequest = afterRequest
        }
        func access() async -> NotificationAccess { current }
        func request() async -> Bool {
            requests += 1
            current = afterRequest
            if case .on = afterRequest { return true }
            return false
        }
    }

    /// Task 13: the closed switch's line when the relay requires an entitlement and this Mac has none (the rule
    /// itself is `SubscriptionModel.blocksClosedNotifications`, tested there). It says what still works.
    func testTheNoEntitlementLineSaysWhatStillWorks() {
        XCTAssertEqual(NotificationSettingsModel.noEntitlementLine,
                       "Needs a trial or a subscription. Banners still show while Farnsworth is open.")
    }

    func testTheAlertsLineSaysWhatMacOSAllows() {
        XCTAssertEqual(NotificationSettingsModel.alertsLine(.on(banners: true, sounds: true, badge: true)), "Banners, Sounds, Badge")
        XCTAssertEqual(NotificationSettingsModel.alertsLine(.on(banners: true, sounds: false, badge: true)), "Banners, Badge")
        XCTAssertEqual(NotificationSettingsModel.alertsLine(.on(banners: false, sounds: false, badge: false)),
                       "On, with no banners, sounds or badge.")
        // Never asked and turned off read the same: either way nothing arrives (founder, 2026-11-10).
        XCTAssertEqual(NotificationSettingsModel.alertsLine(.off), "Off")
        XCTAssertEqual(NotificationSettingsModel.alertsLine(.notAsked), "Off")
        XCTAssertEqual(NotificationSettingsModel.alertsLine(.unknown), "")
    }

    /// One button. Off offers Turn On: the prompt while macOS has never asked (System Settings does not
    /// list Farnsworth until then), else Farnsworth's page in System Settings (a refused prompt never
    /// shows again). On offers Manage.
    func testOneButtonWhoseActionFollowsTheState() {
        XCTAssertEqual(NotificationSettingsModel.button(.notAsked), .turnOn(prompt: true))
        XCTAssertEqual(NotificationSettingsModel.button(.off), .turnOn(prompt: false))
        XCTAssertEqual(NotificationSettingsModel.button(.on(banners: true, sounds: true, badge: true)), .manage)
        XCTAssertNil(NotificationSettingsModel.button(.unknown))
    }

    func testTurningOnAsksAndThenShowsWhatItLeft() async {
        let fake = FakePermission(.notAsked, afterRequest: .on(banners: true, sounds: true, badge: false))
        let model = NotificationSettingsModel(permission: fake)
        await model.refresh()
        XCTAssertEqual(model.access, .notAsked)
        await model.turnOn()
        XCTAssertEqual(fake.requests, 1)
        XCTAssertEqual(model.access, .on(banners: true, sounds: true, badge: false))
    }

    /// Asked after a NEW account's sheet, when it wants notifications and macOS has never asked: the
    /// mini posted nothing because the first-notification prompt had nobody to answer it.
    func testTheSetupSheetAsksOnlyForANewAccountThatWantsNotifications() {
        let ask = NotificationSettingsModel.asksAfterSetup
        XCTAssertTrue(ask(.added, .inbox, .notAsked))
        XCTAssertTrue(ask(.added, .allMail, .notAsked))
        XCTAssertFalse(ask(.added, .none, .notAsked), "an account set to None needs no permission")
        XCTAssertFalse(ask(.added, .inbox, .off), "macOS would show nothing after a refusal")
        XCTAssertFalse(ask(.added, .inbox, .on(banners: true, sounds: true, badge: true)))
        XCTAssertFalse(ask(.added, .inbox, .unknown))
    }

    // MARK: Notify while closed (GRE-284)

    private func freshDefaults() -> UserDefaults {
        let name = "notify-closed-\(UUID().uuidString)"
        let d = UserDefaults(suiteName: name)!
        addTeardownBlock { d.removePersistentDomain(forName: name) }
        return d
    }

    func testSettingsReadsUnsetAsOn() {
        let d = freshDefaults()
        XCTAssertNil(d.object(forKey: PushRegistrar.enabledKey("a1")))
        XCTAssertTrue(NotificationSettingsModel.notifyWhileClosed("a1", defaults: d), "default is on")
        XCTAssertTrue(PushRegistrar.isEnabled("a1", defaults: d))
    }

    func testNotifyWhileClosedFollowsTheSwitchAndUsesTheRegistrarsKey() {
        let d = freshDefaults()
        NotificationSettingsModel.setNotifyWhileClosed(false, for: "a1", defaults: d)
        XCTAssertFalse(NotificationSettingsModel.notifyWhileClosed("a1", defaults: d))
        NotificationSettingsModel.setNotifyWhileClosed(true, for: "a1", defaults: d)
        XCTAssertTrue(d.bool(forKey: PushRegistrar.enabledKey("a1")), "writes push.enabled.<id>")
        XCTAssertEqual(PushRegistrar.enabledKey("a1"), "push.enabled.a1")
        XCTAssertTrue(NotificationSettingsModel.notifyWhileClosed("a1", defaults: d))
        XCTAssertTrue(NotificationSettingsModel.notifyWhileClosed("a2", defaults: d), "per account: a2 is unset, so on")
        d.set(false, forKey: PushRegistrar.enabledKey("a2"))
        XCTAssertFalse(NotificationSettingsModel.notifyWhileClosed("a2", defaults: d), "per account")
        // Reads the stored value each time, not a cached one.
        d.set(false, forKey: PushRegistrar.enabledKey("a1"))
        XCTAssertFalse(NotificationSettingsModel.notifyWhileClosed("a1", defaults: d))
    }

    /// Founder, 2026-11-30: each account is its own group, headed by its address, so the picker says
    /// what it controls and the closed switch reads as part of it.
    func testTheNotifyWhileClosedCopyIsExact() {
        XCTAssertEqual(NotificationSettingsModel.bannersTitle, "New mail banners")
        XCTAssertEqual(NotificationSettingsModel.notifyWhileClosedTitle, "Also while closed")
        XCTAssertEqual(NotificationSettingsModel.signInLine, "Sign in again to notify while closed")
    }

    /// "None" beside an address read as "no mailbox" (founder, 2026-11-30).
    func testNoBannersIsCalledOff() {
        XCTAssertEqual(NotificationSetting.none.title, "Off")
        XCTAssertEqual(NotificationSetting.inbox.title, "Inbox only", "founder, 2026-12-08")
        XCTAssertEqual(NotificationSetting.allMail.title, "All Mail")
    }

    /// With banners off, push is not registered for the account, so the closed switch does nothing:
    /// it is shown disabled rather than on and clickable.
    func testTheClosedSwitchIsDisabledWhenBannersAreOff() {
        XCTAssertFalse(NotificationSettingsModel.closedSwitchEnabled(.none))
        XCTAssertTrue(NotificationSettingsModel.closedSwitchEnabled(.inbox))
        XCTAssertTrue(NotificationSettingsModel.closedSwitchEnabled(.allMail))
    }

    func testTheSignInLineShowsOnlyWithoutTheIdentityScopes() {
        XCTAssertTrue(NotificationSettingsModel.needsIdentitySignIn(grantsIdentity: false))
        XCTAssertFalse(NotificationSettingsModel.needsIdentitySignIn(grantsIdentity: true))
    }

    func testARowKnowsWhetherItsAccountGrantedIdentity() {
        let old = Account(id: "old", email: "o@x.com", grantedScopes: AccountServices.gmailScopes.joined(separator: " "))
        let new = Account(id: "new", email: "n@x.com",
                          grantedScopes: (AccountServices.gmailScopes + AccountServices.identityScopes).joined(separator: " "))
        XCTAssertFalse(AccountsSettingsModel.Row(account: old, state: .upToDate).grantsIdentity)
        XCTAssertTrue(AccountsSettingsModel.Row(account: new, state: .upToDate).grantsIdentity)
        XCTAssertFalse(AccountsSettingsModel.Row(account: old, state: .upToDate).with(state: .upToDate).grantsIdentity,
                       "with(state:) keeps it")
    }

    private actor IdentityFake: AccountManaging {
        private(set) var asked: [String] = []
        let fail: Bool
        init(fail: Bool = false) { self.fail = fail }
        func addAccount(services: Set<GoogleService>) async throws -> String { "" }
        func removeAccount(id: String) async throws {}
        func reauthorize(id: String) async throws {}
        func connect(id: String, services: Set<GoogleService>) async throws {}
        func connectIdentity(id: String) async throws {
            asked.append(id)
            if fail { throw NSError(domain: "t", code: 1, userInfo: [NSLocalizedDescriptionKey: "Wrong mailbox"]) }
        }
    }

    func testSigningInForNotificationsAsksTheSeamAndTellsTheAppOnSuccessOnly() async throws {
        let s = try MailStore()
        try await s.upsertAccount(Account(id: "a", email: "a@x.com", sortIndex: 0))
        let ok = IdentityFake()
        let model = AccountsSettingsModel(store: s, accounts: ok)
        var told: [String] = []
        model.onIdentityConnected = { told.append($0) }
        await model.load()
        await model.connectIdentity(id: "a")
        let asked = await ok.asked
        XCTAssertEqual(asked, ["a"])
        XCTAssertEqual(told, ["a"])

        let bad = IdentityFake(fail: true)
        let m2 = AccountsSettingsModel(store: s, accounts: bad)
        var told2: [String] = []
        m2.onIdentityConnected = { told2.append($0) }
        await m2.load()
        await m2.connectIdentity(id: "a")
        XCTAssertTrue(told2.isEmpty)
        XCTAssertEqual(m2.errorMessage, "Wrong mailbox")
    }

    func testConnectIdentityFailureShowsTheError() async throws {
        let s = try MailStore()
        try await s.upsertAccount(Account(id: "a", email: "a@x.com", sortIndex: 0))
        let model = AccountsSettingsModel(store: s, accounts: IdentityFake(fail: true))
        await model.load()
        await model.connectIdentity(id: "a")
        // What the pane shows under its Accounts section: the model's message, and no waiting row.
        XCTAssertEqual(NotificationSettingsModel.signInError(model.errorMessage), "Wrong mailbox")
        XCTAssertEqual(NotificationSettingsModel.signInRow(rowID: "a", signingInAgain: model.signingInAgain), .idle)
    }

    private actor SlowIdentityFake: AccountManaging {
        func addAccount(services: Set<GoogleService>) async throws -> String { "" }
        func removeAccount(id: String) async throws {}
        func reauthorize(id: String) async throws {}
        func connect(id: String, services: Set<GoogleService>) async throws {}
        func connectIdentity(id: String) async throws { try await Task.sleep(nanoseconds: 60_000_000_000) }
    }

    func testCanceledConnectShowsNoErrorAndWaitingRowOffersCancel() async throws {
        let s = try MailStore()
        try await s.upsertAccount(Account(id: "a", email: "a@x.com", sortIndex: 0))
        try await s.upsertAccount(Account(id: "b", email: "b@x.com", sortIndex: 1))
        let model = AccountsSettingsModel(store: s, accounts: SlowIdentityFake())
        await model.load()
        let wait = Task { await model.connectIdentity(id: "a") }
        // Bounded: a sign-in that never starts fails the test instead of hanging the suite.
        var yields = 0
        while model.signingInAgain == nil {
            guard yields < 1000 else {
                XCTFail("Sign In Again never started")
                model.cancelSignInAgain(); wait.cancel()
                return
            }
            yields += 1
            await Task.yield()
        }
        XCTAssertEqual(NotificationSettingsModel.signInRow(rowID: "a", signingInAgain: model.signingInAgain), .waiting)
        XCTAssertEqual(NotificationSettingsModel.signInRow(rowID: "b", signingInAgain: model.signingInAgain), .otherBusy)
        model.cancelSignInAgain()
        await wait.value
        XCTAssertNil(model.errorMessage)
        XCTAssertNil(model.signingInAgain)
        XCTAssertNil(NotificationSettingsModel.signInError(model.errorMessage))
        XCTAssertEqual(NotificationSettingsModel.signInRow(rowID: "a", signingInAgain: model.signingInAgain), .idle)
    }

    func testTheSystemSettingsLinkNamesFarnsworth() {
        XCTAssertEqual(NotificationSettingsModel.systemSettingsURL.absoluteString,
                       "x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=com.greenwichsteps.farnsworth")
    }
}

/// 2026-11-10 product review: during a first sync Gmail refused the send-as read, and Settings >
/// Signatures told a signed-in user to sign in.
final class SignaturePaneTextTests: XCTestCase {
    func testAFailedReadIsNeverSignIn() {
        XCTAssertFalse(SignatureSettingsPane.emptyText(failed: true).contains("Sign in"))
        XCTAssertEqual(SignatureSettingsPane.emptyText(failed: true), "Couldn't read your signatures from Gmail.")
        XCTAssertTrue(SignatureSettingsPane.emptyText(failed: false).hasPrefix("Sign in"))
    }
}
