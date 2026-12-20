import XCTest
import GmailAPI
import MailStore
@testable import GmailSync

/// Adopting a signed-in account (GRE-205). Every test here is about the duplicate guard, because
/// that is the only thing in this file that can lose data: two account rows over one Gmail mailbox
/// double every message, split the sync cursor, and cannot be detected afterwards.
final class AccountManagerTests: XCTestCase {
    /// A fresh store already holds the account the migration created, with no address yet.
    private func freshStore() async throws -> MailStore {
        let store = try MailStore()
        let accounts = try await store.accounts()
        XCTAssertEqual(accounts.map(\.id), [Account.migratedID], "the fixture assumes the migrated account")
        XCTAssertNil(accounts[0].email)
        // A non-zero sortIndex so "a sign-in does not touch it" can actually fail. At 0 it matches
        // the value a full upsert would reset it to, and the assertion proves nothing.
        var seeded = accounts[0]
        seeded.sortIndex = 3
        try await store.upsertAccount(seeded)
        return store
    }

    private func api(_ address: String) -> FakeGmailAPI {
        let api = FakeGmailAPI(); api.fakeSelfAddress = address; return api
    }

    /// How the account already on disk learns its own address. Until it does, nothing can compare a
    /// second mailbox against it.
    func testTheMigratedAccountLearnsItsAddress() async throws {
        let store = try await freshStore()
        let before = try await store.accounts()[0]
        let outcome = try await AccountManager(store: store).adopt(accountID: Account.migratedID,
                                                                  api: api("lee@greystoneco.example"))
        guard case .updated(let account) = outcome.outcome else { return XCTFail("expected .updated, got \(outcome)") }
        XCTAssertEqual(account.email, "lee@greystoneco.example")
        XCTAssertEqual(outcome.signedInAs, "lee@greystoneco.example")
        XCTAssertFalse(outcome.mustForgetCredentials)
        let after = try await store.accounts()
        XCTAssertEqual(after.count, 1)
        // Read BACK from the store, not off the returned value. The returned account is built from
        // the pre-write copy, so asserting against it compares two reads taken before the write and
        // passes even when the write resets these columns — which is exactly what it is guarding.
        XCTAssertEqual(after[0].addedAt, before.addedAt)
        XCTAssertEqual(after[0].sortIndex, before.sortIndex)
        XCTAssertEqual(after[0].email, "lee@greystoneco.example")
    }

    func testASecondMailboxIsAddedAfterTheFirstOne() async throws {
        let store = try await freshStore()
        let mgr = AccountManager(store: store)
        _ = try await mgr.adopt(accountID: Account.migratedID, api: api("lee@greystoneco.example"))
        let outcome = try await mgr.adopt(accountID: "acct-2", api: api("lee@personal.example"))
        guard case .added(let account) = outcome.outcome else { return XCTFail("expected .added, got \(outcome)") }
        XCTAssertEqual(account.email, "lee@personal.example")
        XCTAssertEqual(account.sortIndex, 4, "a new account goes last, not into the first free slot")
        XCTAssertFalse(outcome.mustForgetCredentials, "a clean add must keep the credentials it just obtained")
        let ids = try await store.accounts().map(\.id)
        XCTAssertEqual(ids, [Account.migratedID, "acct-2"])
    }

    /// The headline guard. Signing in again to a mailbox that is already open must write nothing.
    func testTheSameMailboxIsNeverAddedTwice() async throws {
        let store = try await freshStore()
        let mgr = AccountManager(store: store)
        _ = try await mgr.adopt(accountID: Account.migratedID, api: api("lee@greystoneco.example"))
        let outcome = try await mgr.adopt(accountID: "acct-2", api: api("lee@greystoneco.example"))
        guard case .alreadyPresent(let existing) = outcome.outcome else { return XCTFail("expected .alreadyPresent, got \(outcome)") }
        XCTAssertEqual(existing.id, Account.migratedID, "the caller has to name the account the user already has")
        let ids = try await store.accounts().map(\.id)
        XCTAssertEqual(ids, [Account.migratedID], "a rejected adoption must leave no row behind")
    }

    func testTheDuplicateGuardIgnoresCase() async throws {
        let store = try await freshStore()
        let mgr = AccountManager(store: store)
        _ = try await mgr.adopt(accountID: Account.migratedID, api: api("Lee@Greystoneco.example"))
        let outcome = try await mgr.adopt(accountID: "acct-2", api: api("lee@greystoneco.example"))
        guard case .alreadyPresent = outcome.outcome else { return XCTFail("expected .alreadyPresent, got \(outcome)") }
    }

    /// Gmail ignores dots when routing to a consumer address, and this guard deliberately does not:
    /// two Workspace domains that treat them as significant would be merged into one account, which
    /// is worse than the duplicate it would prevent.
    func testTwoAddressesDifferingOnlyByADotAreDifferentMailboxes() async throws {
        let store = try await freshStore()
        let mgr = AccountManager(store: store)
        _ = try await mgr.adopt(accountID: Account.migratedID, api: api("l.ee@greystoneco.example"))
        let outcome = try await mgr.adopt(accountID: "acct-2", api: api("lee@greystoneco.example"))
        guard case .added = outcome.outcome else { return XCTFail("expected .added, got \(outcome)") }
    }

    /// An account whose address was never resolved cannot be compared, so adding a mailbox next to it
    /// could silently duplicate it. Refusing is the recoverable direction.
    func testAdoptionRefusesWhileAnotherAccountsAddressIsUnknown() async throws {
        let store = try await freshStore()
        let mgr = AccountManager(store: store)
        do {
            _ = try await mgr.adopt(accountID: "acct-2", api: api("lee@personal.example"))
            XCTFail("expected a refusal while the migrated account's address is unknown")
        } catch let error as AccountManager.AccountError {
            XCTAssertEqual(error, .addressesUnresolved([Account.migratedID]))
        }
        let ids = try await store.accounts().map(\.id)
        XCTAssertEqual(ids, [Account.migratedID])
    }

    /// The refusal must not lock the user out of the very account it is complaining about, or an
    /// unresolved address would be unrecoverable.
    func testAnUnresolvedAccountCanStillResolveItself() async throws {
        let store = try await freshStore()
        let outcome = try await AccountManager(store: store).adopt(accountID: Account.migratedID,
                                                                  api: api("lee@greystoneco.example"))
        guard case .updated = outcome.outcome else { return XCTFail("expected .updated, got \(outcome)") }
    }

    /// The launch path, and the reason the refusal is scoped to NEW accounts. A sibling account whose
    /// credentials are broken must not stop this one resolving its own address: nothing is being
    /// created, so there is nothing to duplicate.
    func testResolvingAnAddressIsNotBlockedByAnotherAccountBeingUnresolved() async throws {
        let store = try await freshStore()
        try await store.upsertAccount(Account(id: "acct-2", sortIndex: 1))   // signed out, address unknown
        let outcome = try await AccountManager(store: store).adopt(accountID: Account.migratedID,
                                                                  api: api("lee@greystoneco.example"))
        guard case .updated(let account) = outcome.outcome else { return XCTFail("expected .updated, got \(outcome)") }
        XCTAssertEqual(account.email, "lee@greystoneco.example")
    }

    /// The headline refusal, and the one the duplicate scan CANNOT catch: the mailbox just signed
    /// into is not yet a row at all, so nothing above sees it. Writing the address here would record,
    /// as fact, that this account IS the new mailbox while every message, sync cursor and queued
    /// triage under its id still belongs to the old one.
    func testSigningInAsAMailboxThisAccountIsNotIsRefusedAndWritesNothing() async throws {
        let store = try await freshStore()
        let mgr = AccountManager(store: store)
        _ = try await mgr.adopt(accountID: Account.migratedID, api: api("work@greystoneco.example"))
        let outcome = try await mgr.adopt(accountID: Account.migratedID, api: api("personal@example.com"))
        guard case .mailboxChanged(let expected, let knownAddress) = outcome.outcome else {
            return XCTFail("expected .mailboxChanged, got \(outcome)")
        }
        XCTAssertEqual(expected.email, "work@greystoneco.example", "the caller has to name what it expected")
        XCTAssertEqual(knownAddress, "work@greystoneco.example", "carried so the message needs no fallback")
        XCTAssertEqual(outcome.signedInAs, "personal@example.com")
        XCTAssertTrue(outcome.mustForgetCredentials,
                      "the token is already in this account's Keychain entry and is the wrong mailbox's")
        let stored = try await store.account(id: Account.migratedID)
        XCTAssertEqual(stored?.email, "work@greystoneco.example", "a refused sign-in must write nothing")
    }

    /// The refusal must not fire on an ordinary re-auth, or an expired token would be unrecoverable.
    /// Case is absorbed here exactly as it is in the duplicate scan.
    func testSigningTheSameMailboxBackInIsNotRefused() async throws {
        let store = try await freshStore()
        let mgr = AccountManager(store: store)
        _ = try await mgr.adopt(accountID: Account.migratedID, api: api("work@greystoneco.example"))
        let outcome = try await mgr.adopt(accountID: Account.migratedID, api: api("Work@Greystoneco.example"))
        guard case .updated = outcome.outcome else { return XCTFail("expected .updated, got \(outcome)") }
        XCTAssertFalse(outcome.mustForgetCredentials)
    }

    /// One flag, so a caller never has to remember which outcomes mean "throw the token away".
    func testEveryRefusalTellsTheCallerToForgetTheCredentials() async throws {
        let store = try await freshStore()
        let mgr = AccountManager(store: store)
        _ = try await mgr.adopt(accountID: Account.migratedID, api: api("work@greystoneco.example"))
        _ = try await mgr.adopt(accountID: "acct-2", api: api("personal@example.com"))
        let intoAnotherRow = try await mgr.adopt(accountID: "acct-2", api: api("work@greystoneco.example"))
        let intoNoRow = try await mgr.adopt(accountID: "acct-2", api: api("third@example.com"))
        XCTAssertTrue(intoAnotherRow.mustForgetCredentials)
        XCTAssertTrue(intoNoRow.mustForgetCredentials)
    }

    /// Signing an EXISTING account back in can land on the wrong Google account, because the chooser
    /// belongs to the user. Writing that address would leave two rows claiming one mailbox while the
    /// mail already filed under this id belongs to neither.
    func testReauthenticatingIntoAMailboxAnotherAccountHoldsIsRefused() async throws {
        let store = try await freshStore()
        let mgr = AccountManager(store: store)
        _ = try await mgr.adopt(accountID: Account.migratedID, api: api("work@greystoneco.example"))
        _ = try await mgr.adopt(accountID: "acct-2", api: api("personal@example.com"))
        let outcome = try await mgr.adopt(accountID: "acct-2", api: api("work@greystoneco.example"))
        guard case .alreadyPresent(let existing) = outcome.outcome else { return XCTFail("expected .alreadyPresent, got \(outcome)") }
        XCTAssertEqual(existing.id, Account.migratedID)
        let stored = try await store.account(id: "acct-2")
        XCTAssertEqual(stored?.email, "personal@example.com", "the wrong sign-in must not rewrite the row")
    }

    // MARK: confirmSignedIn — the rule that runs the moment a browser sign-in returns

    /// An actor box, because `forgetCredentials` is an escaping async closure and the count has to
    /// survive it. Counting CALLS, not a Bool: forgetting twice would be as wrong as not at all.
    private actor ForgetCount {
        private(set) var calls = 0
        func record() { calls += 1 }
    }

    func testAWrongMailboxDiscardsTheCredentialsAndSaysWhichAccountWasExpected() async throws {
        let store = try await freshStore()
        let mgr = AccountManager(store: store)
        _ = try await mgr.adopt(accountID: Account.migratedID, api: api("work@greystoneco.example"))
        let forgotten = ForgetCount()
        do {
            try await mgr.confirmSignedIn(accountID: Account.migratedID,
                                          api: api("personal@example.com")) { await forgotten.record() }
            XCTFail("expected a refusal")
        } catch let error as AccountManager.AccountError {
            XCTAssertEqual(error, .signedInAsAnotherMailbox(expected: "work@greystoneco.example",
                                                            signedInAs: "personal@example.com"))
            // The message names both addresses, because "you picked the wrong one" is useless
            // without saying which is which.
            let text = try XCTUnwrap(error.errorDescription)
            XCTAssertTrue(text.contains("work@greystoneco.example") && text.contains("personal@example.com"),
                          "the message has to name both addresses: \(text)")
        }
        let calls = await forgotten.calls
        XCTAssertEqual(calls, 1, "a wrong mailbox's token must not stay in this account's Keychain entry")
    }

    /// The two refusals need DIFFERENT copy. An earlier cut discriminated on a value that was never
    /// nil, so this one rendered as "This account is X, but you signed in as X".
    func testAMailboxAnotherAccountHoldsGetsItsOwnMessage() async throws {
        let store = try await freshStore()
        let mgr = AccountManager(store: store)
        _ = try await mgr.adopt(accountID: Account.migratedID, api: api("work@greystoneco.example"))
        _ = try await mgr.adopt(accountID: "acct-2", api: api("personal@example.com"))
        let forgotten = ForgetCount()
        do {
            try await mgr.confirmSignedIn(accountID: "acct-2",
                                          api: api("work@greystoneco.example")) { await forgotten.record() }
            XCTFail("expected a refusal")
        } catch let error as AccountManager.AccountError {
            XCTAssertEqual(error, .mailboxAlreadyOpen(signedInAs: "work@greystoneco.example"))
            let text = try XCTUnwrap(error.errorDescription)
            XCTAssertFalse(text.contains("This account is"), "this is the wrong refusal's copy: \(text)")
        }
        let calls = await forgotten.calls
        XCTAssertEqual(calls, 1)
    }

    /// **The D1 rule.** A token we could not VERIFY is discarded too, not kept. Nothing else ever
    /// re-checks it: "Try Again" on the failure card goes through `start()` and `hasSilentCredentials`,
    /// never back through the sign-in, so an unverified token would refresh perfectly and the next
    /// launch would sync with it.
    func testATokenThatCouldNotBeCheckedIsDiscardedToo() async throws {
        let store = try await freshStore()
        let mgr = AccountManager(store: store)
        _ = try await mgr.adopt(accountID: Account.migratedID, api: api("work@greystoneco.example"))
        let broken = api("personal@example.com")
        broken.selfAddressError = .http(status: 500, body: "boom")
        let forgotten = ForgetCount()
        do {
            try await mgr.confirmSignedIn(accountID: Account.migratedID, api: broken) { await forgotten.record() }
            XCTFail("expected the underlying failure to propagate")
        } catch is AccountManager.AccountError {
            XCTFail("an unreachable /profile is not a refusal; the real error has to reach the user")
        } catch {}
        let calls = await forgotten.calls
        XCTAssertEqual(calls, 1, "an unverifiable token is treated as a wrong one")
    }

    /// Review 4-accounts-signin #1: the first account (`primary`) was removed and the one left is signed
    /// out. The welcome screen signs in under `primary`, and the mailbox chosen is the remaining
    /// account's: that is signing it back in, so the sign-in belongs to that account, not a refusal.
    func testTheWelcomeSignInSignsARemainingSignedOutAccountBackIn() async throws {
        let store = try await freshStore()
        let mgr = AccountManager(store: store)
        // As a tester gets there: the first account, a second, then the first removed.
        _ = try await mgr.adopt(accountID: Account.migratedID, api: api("first@example.com"))
        _ = try await mgr.adopt(accountID: "acct-2", api: api("personal@example.com"))
        try await store.removeAccount(id: Account.migratedID)
        let forgotten = ForgetCount()
        let owner = try await mgr.confirmWelcomeSignIn(accountID: Account.migratedID,
                                                       api: api("personal@example.com"),
                                                       isSignedOut: { $0 == "acct-2" }) { await forgotten.record() }
        XCTAssertEqual(owner, "acct-2")
        let calls = await forgotten.calls
        XCTAssertEqual(calls, 0, "the credentials are handed over, not discarded")
        let primary = try await store.account(id: Account.migratedID)
        XCTAssertNil(primary, "no second row for the same mailbox")
    }

    /// Still refused when that account is signed in (it is open; nothing to sign back in), and when the
    /// welcome screen's own account exists with its own mailbox (the chooser pick was wrong).
    func testTheWelcomeSignInStillRefusesAMailboxThatIsOpenOrNotOurs() async throws {
        let store = try await freshStore()
        let mgr = AccountManager(store: store)
        // As a tester gets there: the first account, a second, then the first removed.
        _ = try await mgr.adopt(accountID: Account.migratedID, api: api("first@example.com"))
        _ = try await mgr.adopt(accountID: "acct-2", api: api("personal@example.com"))
        try await store.removeAccount(id: Account.migratedID)
        let forgotten = ForgetCount()
        do {
            _ = try await mgr.confirmWelcomeSignIn(accountID: Account.migratedID, api: api("personal@example.com"),
                                                   isSignedOut: { _ in false }) { await forgotten.record() }
            XCTFail("expected a refusal")
        } catch let error as AccountManager.AccountError {
            XCTAssertEqual(error, .mailboxAlreadyOpen(signedInAs: "personal@example.com"))
        }
        _ = try await mgr.adopt(accountID: Account.migratedID, api: api("work@greystoneco.example"))
        do {
            _ = try await mgr.confirmWelcomeSignIn(accountID: Account.migratedID, api: api("personal@example.com"),
                                                   isSignedOut: { _ in true }) { await forgotten.record() }
            XCTFail("expected a refusal")
        } catch let error as AccountManager.AccountError {
            XCTAssertEqual(error, .mailboxAlreadyOpen(signedInAs: "personal@example.com"))
        }
        let calls = await forgotten.calls
        XCTAssertEqual(calls, 2)
    }

    /// Review 4-accounts-signin #3: on a fresh Mac the store holds only the migration's placeholder
    /// (`primary`, no address, never synced). Add Account in Settings signs in under that id, as the
    /// first sign-in, rather than adding a second row the placeholder then blocks.
    func testAddAccountOnAFreshMacSignsInAsTheFirstAccount() async throws {
        let store = try await freshStore()
        let id = try await AccountManager(store: store).idForNewAccount()
        XCTAssertEqual(id, Account.migratedID)
        let placeholders = try await store.placeholderAccountIDs()
        XCTAssertEqual(placeholders, [Account.migratedID])
    }

    func testAddAccountWithASignedInAccountGetsANewID() async throws {
        let store = try await freshStore()
        _ = try await AccountManager(store: store).adopt(accountID: Account.migratedID, api: api("first@example.com"))
        let id = try await AccountManager(store: store).idForNewAccount()
        XCTAssertNil(id)
        let placeholders = try await store.placeholderAccountIDs()
        XCTAssertEqual(placeholders, [])
    }

    /// And the ordinary case keeps them, or every sign-in would loop.
    func testAGoodSignInKeepsItsCredentials() async throws {
        let store = try await freshStore()
        let forgotten = ForgetCount()
        try await AccountManager(store: store)
            .confirmSignedIn(accountID: Account.migratedID,
                             api: api("work@greystoneco.example")) { await forgotten.record() }
        let calls = await forgotten.calls
        XCTAssertEqual(calls, 0)
        let stored = try await store.account(id: Account.migratedID)
        XCTAssertEqual(stored?.email, "work@greystoneco.example")
    }

    /// `confirmSignedIn`'s OTHER clean outcome, and untested until now: every test above that calls
    /// `confirmSignedIn` runs against the migrated account, which already has a row, so all of them
    /// take `adopt`'s `.updated` branch. `LiveAccountManagement.addAccount` always calls
    /// `confirmSignedIn` with a BRAND-NEW id, which takes `.added` instead -- a branch this file had
    /// only ever exercised through bare `adopt`, never through the guard that actually decides whether
    /// to keep the token. The assertion with teeth is the forgotten count: a future change that forgot
    /// credentials on a successful add would sign the user straight back out of the account they just
    /// added, and nothing before this test would have caught it.
    func testAddingANewMailboxThroughConfirmSignedInKeepsItsCredentials() async throws {
        let store = try await freshStore()
        _ = try await AccountManager(store: store).adopt(accountID: Account.migratedID,
                                                          api: api("work@greystoneco.example"))
        let forgotten = ForgetCount()
        try await AccountManager(store: store)
            .confirmSignedIn(accountID: "acct-2",
                             api: api("lee@personal.example")) { await forgotten.record() }
        let calls = await forgotten.calls
        XCTAssertEqual(calls, 0, "a successful add must not forget the credentials it just obtained,"
                      + " or Add Account would sign the user right back out with nothing to say so")
        let stored = try await store.account(id: "acct-2")
        XCTAssertEqual(stored?.email, "lee@personal.example")
    }
}
