import XCTest
import MailStore
@testable import FarnsworthUI

/// The welcome screen wired in (`app/invitation-plan.md`, Task 3): which step the signed-out window opens on,
/// the choice and Back, the paid card's two copies, and the refusal on the signing-in screen.
@MainActor
final class SignInWelcomeTests: XCTestCase {
    /// Signs in at once. The build has a client of ours unless told otherwise.
    struct Auth: Authenticating {
        var hasBuiltInClient = true
        func signInInteractively(services: Set<GoogleService>) async throws {}
        func hasSilentCredentials(accountID: String) async -> Bool { false }
        var clientReader: any GoogleClientReading {
            OwnClientStepModelTests.FakeReader(hasBuiltInClient: hasBuiltInClient)
        }
    }

    /// Knows which accounts sign in through their own client, and which client.
    struct Accounts: AccountManaging {
        var clients: [String: GoogleClientCredentials] = [:]
        func ownClient(id: String) async -> GoogleClientCredentials? { clients[id] }
        func usesOwnClient(id: String) async -> Bool { clients[id] != nil }
        func addAccount(services: Set<GoogleService>) async throws -> String { "" }
        func removeAccount(id: String) async throws {}
        func reauthorize(id: String) async throws {}
        func connect(id: String, services: Set<GoogleService>) async throws {}
        func connectIdentity(id: String) async throws {}
    }

    private let mine = GoogleClientCredentials(id: "mine.apps.googleusercontent.com", secret: "my-secret")

    private func signedOut(_ store: MailStore, builtIn: Bool = true,
                           clients: [String: GoogleClientCredentials] = [:]) async -> SessionModel {
        let m = SessionModel(store: store, auth: Auth(hasBuiltInClient: builtIn), sync: NoSync(), flush: NoFlush(),
                             accounts: Accounts(clients: clients))
        await m.start()
        if case .signedOut = m.phase {} else { XCTFail("expected signedOut, got \(m.phase)") }
        return m
    }

    /// The first account signed in before (its address is known), as when every account's sign-in expired.
    private func signedInBefore() async throws -> MailStore {
        let s = try MailStore()
        try await s.setAccountEmail(id: Account.migratedID, email: "a@example.com")
        return s
    }

    // MARK: which step `.signedOut` opens on

    /// A new install (the store's first account has never signed in) chooses between the two ways.
    func testANewInstallOpensOnTheChoice() async throws {
        let m = await signedOut(try MailStore())
        XCTAssertEqual(m.welcome, .choice)
    }

    /// Continue opens that way's sign-in with Back, and Back returns to the choice. The client step follows the
    /// way: off for ours, on for the person's own.
    func testContinueOpensThatWaysSignInWithBackAndBackReturns() async throws {
        let m = await signedOut(try MailStore())

        m.chooseWay(.ours)
        XCTAssertEqual(m.welcome, .signIn(.ours, back: .choice))
        XCTAssertFalse(m.ownClientStep.isOn, "the paid way signs in through ours")
        m.goBack()
        XCTAssertEqual(m.welcome, .choice)

        m.chooseWay(.own)
        XCTAssertEqual(m.welcome, .signIn(.own, back: .choice))
        XCTAssertTrue(m.ownClientStep.isOn, "the free way asks for the person's own client")
        m.goBack()
        XCTAssertEqual(m.welcome, .choice)

        m.chooseWay(.ours)
        XCTAssertFalse(m.ownClientStep.isOn, "choosing ours after own turns the client step off again")
    }

    /// A build with no client of ours has one way: straight to it, no choice and no Back.
    func testABuildWithoutOurClientGoesStraightToTheFreeWayWithNoBack() async throws {
        let m = await signedOut(try MailStore(), builtIn: false)
        XCTAssertEqual(m.welcome, .signIn(.own, back: nil))
        XCTAssertTrue(m.ownClientStep.isOn)
    }

    /// Signing in again through ours (the weekly expiry while Google reviews Farnsworth): back to that way, no
    /// choice and no Back.
    func testSigningInAgainThroughOursSkipsTheChoice() async throws {
        let m = await signedOut(try await signedInBefore())
        XCTAssertEqual(m.welcome, .signIn(.ours, back: nil))
        XCTAssertFalse(m.ownClientStep.isOn)
    }

    /// Signing in again through the account's own client: back to the free way with that client filled in, so
    /// Google's button is ready and nothing has to be found again.
    func testSigningInAgainThroughItsOwnClientSkipsTheChoiceWithTheClientFilledIn() async throws {
        let m = await signedOut(try await signedInBefore(), clients: [Account.migratedID: mine])
        XCTAssertEqual(m.welcome, .signIn(.own, back: nil))
        XCTAssertTrue(m.ownClientStep.isOn)
        XCTAssertEqual(m.ownClientStep.clientID, mine.id)
        XCTAssertEqual(m.ownClientStep.clientSecret, mine.secret)
        XCTAssertTrue(m.ownClientStep.isReady)
        XCTAssertEqual(m.ownClientStep.choice(), .own(mine))
    }

    /// A build with no client of ours, signing in again: the one way, with the account's client filled in.
    func testABuildWithoutOurClientSigningInAgainFillsInTheClient() async throws {
        let m = await signedOut(try await signedInBefore(), builtIn: false, clients: [Account.migratedID: mine])
        XCTAssertEqual(m.welcome, .signIn(.own, back: nil))
        XCTAssertEqual(m.ownClientStep.clientID, mine.id)
    }

    /// Some account signed in before, but not the one onboarding signs in (the first account was removed, the
    /// rest signed out): which way it took is not known, so the single screen with both, no choice and no Back.
    func testWhenTheWayCannotBeKnownTheSingleScreenShows() async throws {
        let s = try MailStore()
        try await s.removeAccount(id: Account.migratedID)
        try await s.upsertAccount(Account(id: "second", email: "b@example.com", sortIndex: 0))
        let m = await signedOut(s, clients: ["second": mine])
        XCTAssertEqual(m.welcome, .signIn(nil, back: nil))
    }

    // MARK: signing in again says the mail is kept (review 2026-12-18, accounts #3)

    func testAReturningPersonIsToldTheirMailIsStillHere() async throws {
        let s = try await signedInBefore()
        try await s.setSyncState(SyncState(historyId: "100"))
        let m = await signedOut(s)
        XCTAssertEqual(m.returning, .account("a@example.com"))
        let line = OnboardingView.returningLine(.account("a@example.com"))
        XCTAssertTrue(line.contains("a@example.com") && line.contains("still on this Mac"), line)
    }

    /// A new install has no mail to speak of; nor has a first sign-in that failed after its address was
    /// recorded, before anything was downloaded.
    func testSomeoneWithNoMailHereIsNotToldItIsKept() async throws {
        let fresh = await signedOut(try MailStore())
        XCTAssertNil(fresh.returning)
        let neverSynced = await signedOut(try await signedInBefore())
        XCTAssertNil(neverSynced.returning)
    }

    /// The first account was removed and the rest signed out: any of them may sign in.
    func testWithSeveralOtherAccountsNoOneIsNamed() async throws {
        let s = try MailStore()
        try await s.removeAccount(id: Account.migratedID)
        for (i, id) in ["b", "c"].enumerated() {
            try await s.upsertAccount(Account(id: id, email: "\(id)@example.com", sortIndex: i))
            try await s.setSyncState(SyncState(historyId: "1", accountId: id))
            let m = await signedOut(s)
            XCTAssertEqual(m.returning, i == 0 ? .account("b@example.com") : .several)
        }
    }

    /// Removing the last account from the mailbox opens the welcome screen again, at the choice.
    func testRemovingTheLastAccountOpensTheChoice() async throws {
        let s = try MailStore()
        try await s.setSyncState(SyncState(historyId: "100"))
        let m = SessionModel(store: s, auth: SessionModelTests.FakeAuth(signedIn: [Account.migratedID]),
                             sync: SessionModelTests.FakeSync(), flush: NoFlush(), accounts: Accounts())
        await m.start()
        guard case .ready = m.phase else { return XCTFail("expected ready, got \(m.phase)") }
        try await s.removeAccount(id: Account.migratedID)
        await m.accountsChanged()
        guard case .signedOut = m.phase else { return XCTFail("expected signedOut, got \(m.phase)") }
        XCTAssertEqual(m.welcome, .choice)
    }

    // MARK: the paid card

    func testThePaidCardBeforeGoogleVerifiesFarnsworth() {
        let card = SignInWayView.paidCard(offer: .closedBeta, state: .none(trialUsed: false))
        XCTAssertEqual(card.points, ["New mail notifications even when Farnsworth is closed",
                                     "Free during the closed beta, for people invited from the waitlist"])
        XCTAssertEqual(card.note, "Until the beta ends, Google signs you out once a week.")
        XCTAssertTrue(card.showsWaitlist)
        XCTAssertEqual(SignInWayView.waitlistTitle, "No invitation yet? Join the waitlist")
        XCTAssertEqual(SignInWayView.waitlistURL.absoluteString, "https://farnsworthsteps.com/#hero")
    }

    func testThePaidCardOnceTheSubscriptionIsOffered() {
        let card = SignInWayView.paidCard(offer: .onSale, state: .none(trialUsed: false))
        XCTAssertEqual(card.points, ["New mail notifications even when Farnsworth is closed",
                                     "14 days free, no credit card needed"])
        XCTAssertNil(card.note)
        XCTAssertFalse(card.showsWaitlist)
    }

    /// Founder, 2026-12-12 ("Price says Included"): once the subscription is on sale, the card follows this Mac.
    func testThePaidCardOnSaleFollowsThisMacsSubscription() {
        let notifications = "New mail notifications even when Farnsworth is closed"
        let through = Date(timeIntervalSince1970: 1_800_000_000)
        let fresh = SignInWayView.paidCard(offer: .onSale, state: .none(trialUsed: false))
        XCTAssertEqual(fresh.price, "$12 a year")
        XCTAssertEqual(fresh.points, [notifications, "14 days free, no credit card needed"])

        let used = SignInWayView.paidCard(offer: .onSale, state: .none(trialUsed: true))
        XCTAssertEqual(used.price, "$12 a year")
        XCTAssertEqual(used.points, [notifications, "One subscription covers up to 3 Macs"], "no trial it cannot start")

        let trial = SignInWayView.paidCard(offer: .onSale, state: .trial(daysLeft: 9, through: through))
        XCTAssertEqual(trial.price, "$12 a year")
        XCTAssertEqual(trial.points, [notifications, "Included in your free trial (9 days left)"])
        XCTAssertEqual(SignInWayView.paidCard(offer: .onSale, state: .trial(daysLeft: 1, through: through)).points.last,
                       "Included in your free trial (1 day left)")

        let subscribed = SignInWayView.paidCard(offer: .onSale, state: .subscribed(through: through))
        XCTAssertEqual(subscribed.price, "Included", "a subscriber is not asked for $12 again")
        XCTAssertEqual(subscribed.points, [notifications, "Part of this Mac's subscription"])

        for card in [fresh, used, trial, subscribed] {
            XCTAssertNil(card.note)
            XCTAssertFalse(card.showsWaitlist)
        }
    }

    /// During the closed beta the card is the closed beta's, whatever this Mac holds (only the founder and comps
    /// hold a subscription then, and Google's list and weekly sign-in apply to them too).
    func testTheClosedBetaCardIgnoresThisMacsSubscription() {
        let through = Date(timeIntervalSince1970: 1_800_000_000)
        let beta = SignInWayView.paidCard(offer: .closedBeta, state: .none(trialUsed: false))
        XCTAssertEqual(beta.price, "$12 a year")
        XCTAssertEqual(SignInWayView.paidCard(offer: .closedBeta, state: .subscribed(through: through)), beta)
        XCTAssertEqual(SignInWayView.paidCard(offer: .closedBeta, state: .trial(daysLeft: 3, through: through)), beta)
    }

    /// Before the relay has ever answered (a first launch offline): only what is true either way.
    func testThePaidCardBeforeTheRelayAnswersSaysOnlyWhatIsTrueEitherWay() {
        let card = SignInWayView.paidCard(offer: .unknown, state: .none(trialUsed: false))
        XCTAssertEqual(card.price, "$12 a year")
        XCTAssertEqual(card.points, ["New mail notifications even when Farnsworth is closed"])
        XCTAssertNil(card.note, "no weekly sign-out: it may be over")
        XCTAssertFalse(card.showsWaitlist)
    }

    // MARK: the refusal on the signing-in screen

    func testTheRefusalShowsOnlyForASignInThroughOursWhileNotOffered() {
        XCTAssertTrue(SigningInView.showsRefusal(throughOurs: true, offered: false))
        XCTAssertFalse(SigningInView.showsRefusal(throughOurs: true, offered: true))
        XCTAssertFalse(SigningInView.showsRefusal(throughOurs: false, offered: false))
        XCTAssertFalse(SigningInView.showsRefusal(throughOurs: false, offered: true))
    }

    func testTheRefusalCopy() {
        XCTAssertEqual(SigningInView.refusalPrompt, "Google says Access blocked?")
        XCTAssertEqual(SigningInView.refusal, "We couldn't find this Google account on the invite list. The paid version of Farnsworth is currently open only to accounts invited from the waitlist.")
        XCTAssertEqual(SigningInView.waitlistTitle, "Join the waitlist")
        XCTAssertEqual(SigningInView.runItYourselfTitle, "Run it yourself instead")
        XCTAssertEqual(SigningInView.waitlistURL, SignInWayView.waitlistURL)
    }

    private func waitFor(_ predicate: () -> Bool) async {
        let deadline = Date().addingTimeInterval(10)
        while !predicate() && Date() < deadline { try? await Task.sleep(for: .milliseconds(1)) }
    }

    /// Whether `task` finished within 2 s, so a sign-in nothing cancels fails the test instead of hanging the suite.
    private func finishes(_ task: Task<Void, Never>) async -> Bool {
        actor Done { var isSet = false; func set() { isSet = true } }
        let done = Done()
        Task { await task.value; await done.set() }
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            if await done.isSet { return true }
            try? await Task.sleep(for: .milliseconds(1))
        }
        task.cancel()
        return false
    }

    private func isSigningIn(_ m: SessionModel) -> Bool { if case .signingIn = m.phase { return true }; return false }

    /// The session says which client the sign-in in flight goes through: ours (no client) or the person's own.
    func testTheSessionKnowsWhetherTheSignInGoesThroughOurs() async throws {
        for (client, throughOurs) in [(nil, true), (mine, false)] as [(GoogleClientCredentials?, Bool)] {
            let m = SessionModel(store: try MailStore(), auth: SessionModelTests.HangingAuth(), sync: NoSync(),
                                 flush: NoFlush())
            await m.start()
            let signing = Task { await m.signIn(services: Set(GoogleService.allCases), client: client) }
            await waitFor { isSigningIn(m) }
            XCTAssertTrue(isSigningIn(m))
            XCTAssertEqual(m.signsInThroughOurs, throughOurs, "client \(String(describing: client))")
            m.cancelSignIn()
            let finished = await finishes(signing)
            XCTAssertTrue(finished, "cancel did not unwind the sign-in within 2s")
        }
    }

    /// "Run it yourself instead": the sign-in in flight is canceled (no error card), and the free way's sign-in
    /// opens with its client step on and Back to the choice.
    func testRunItYourselfInsteadCancelsTheSignInAndOpensTheFreeWay() async throws {
        let m = SessionModel(store: try MailStore(), auth: SessionModelTests.HangingAuth(), sync: NoSync(),
                             flush: NoFlush())
        await m.start()
        m.chooseWay(.ours)
        let signing = Task { await m.signIn(services: Set(GoogleService.allCases), client: nil) }
        await waitFor { isSigningIn(m) }

        m.runItYourselfInstead()
        let finished = await finishes(signing)
        XCTAssertTrue(finished, "the sign-in in flight was not canceled")

        guard case .signedOut = m.phase else { return XCTFail("expected signedOut, got \(m.phase)") }
        XCTAssertEqual(m.welcome, .signIn(.own, back: .choice))
        XCTAssertTrue(m.ownClientStep.isOn)
    }

    /// Someone signing in again through ours, turned away, runs it themselves instead: Back returns them to their
    /// own way's sign-in, never to the choice (design, "Returning people").
    func testRunItYourselfInsteadWhenSigningInAgainGoesBackToTheirOwnWay() async throws {
        let m = SessionModel(store: try await signedInBefore(), auth: SessionModelTests.HangingAuth(), sync: NoSync(),
                             flush: NoFlush(), accounts: Accounts())
        await m.start()
        XCTAssertEqual(m.welcome, .signIn(.ours, back: nil))
        let signing = Task { await m.signIn(services: Set(GoogleService.allCases), client: nil) }
        await waitFor { isSigningIn(m) }

        m.runItYourselfInstead()
        let finished = await finishes(signing)
        XCTAssertTrue(finished, "the sign-in in flight was not canceled")
        XCTAssertEqual(m.welcome, .signIn(.own, back: .signIn(.ours, back: nil)))
        XCTAssertTrue(m.ownClientStep.isOn)

        m.goBack()
        XCTAssertEqual(m.welcome, .signIn(.ours, back: nil), "someone signing in again never sees the choice")
        XCTAssertFalse(m.ownClientStep.isOn, "back on our way, the client step is off again")
    }

    /// Google let the person in through their own client, then the last step failed (as `LiveAuth` can fail after
    /// the mailbox's address is recorded, putting the account's client back to none). The address makes the store
    /// read as someone signing in again through ours; the person's own choice in this run outranks that.
    struct RecordsTheAddressThenFails: Authenticating {
        let store: MailStore
        struct Failed: Error {}
        func signInInteractively(services: Set<GoogleService>) async throws {
            try await store.setAccountEmail(id: Account.migratedID, email: "a@example.com")
            throw Failed()
        }
        func hasSilentCredentials(accountID: String) async -> Bool { false }
    }

    func testAFailedSignInOnTheFreeWayComesBackOnTheFreeWayWithTheClientKept() async throws {
        let s = try MailStore()
        let m = SessionModel(store: s, auth: RecordsTheAddressThenFails(store: s), sync: NoSync(), flush: NoFlush(),
                             accounts: Accounts())
        await m.start()
        m.chooseWay(.own)
        m.ownClientStep.clientID = mine.id
        m.ownClientStep.clientSecret = mine.secret
        await m.signIn(services: Set(GoogleService.allCases), client: mine)
        guard case .failed = m.phase else { return XCTFail("expected failed, got \(m.phase)") }

        await m.retry()
        guard case .signedOut = m.phase else { return XCTFail("expected signedOut, got \(m.phase)") }
        XCTAssertEqual(m.welcome, .signIn(.own, back: .choice), "the way the person chose, with its Back")
        XCTAssertTrue(m.ownClientStep.isOn)
        XCTAssertEqual(m.ownClientStep.clientID, mine.id, "what they typed is still there")
        XCTAssertEqual(m.ownClientStep.clientSecret, mine.secret)
    }

    /// The choice made for the first sign-in is spent once it worked: removing the last account later opens the
    /// choice again, not the way chosen back then.
    func testAfterSigningInThroughAChosenWayRemovingTheLastAccountOpensTheChoice() async throws {
        let s = try MailStore()
        try await s.setSyncState(SyncState(historyId: "100"))
        let m = SessionModel(store: s, auth: SessionModelTests.FakeAuth(), sync: SessionModelTests.FakeSync(),
                             flush: NoFlush(), accounts: Accounts())
        await m.start()
        m.chooseWay(.own)
        await m.signIn(services: Set(GoogleService.allCases), client: mine)
        guard case .ready = m.phase else { return XCTFail("expected ready, got \(m.phase)") }

        try await s.removeAccount(id: Account.migratedID)
        await m.accountsChanged()
        guard case .signedOut = m.phase else { return XCTFail("expected signedOut, got \(m.phase)") }
        XCTAssertEqual(m.welcome, .choice)
    }
}
