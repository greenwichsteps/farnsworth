import XCTest
import GmailAPI
import MailStore
@testable import GmailSync

final class AccountGrantTests: XCTestCase {
    private let gmail = AccountServices.gmailScopes
    private let contacts = AccountServices.scopes(for: .contacts)

    private func store() async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertAccount(Account(id: "a", email: "a@example.com", sortIndex: 0))
        try await s.upsertAccount(Account(id: "b", email: "b@example.com", sortIndex: 1))
        return s
    }

    func testAGrantWithGmailIsRecordedAndTheChosenServicesSwitchOn() async throws {
        let s = try await store()
        try await AccountManager(store: s).recordGrant(accountID: "a", granted: gmail + contacts, enabling: [.contacts, .calendar])
        let a = try await s.account(id: "a")
        XCTAssertEqual(a?.services, [.contacts, .calendar], "switched on even if Google refused one")
        XCTAssertTrue(AccountServices.isUsable(.contacts, account: a!))
        XCTAssertFalse(AccountServices.isUsable(.calendar, account: a!), "refused at Google: reads as not granted")
        let b = try await s.account(id: "b")
        XCTAssertEqual(b?.services, [])
    }

    func testAGrantWithoutGmailIsRefusedAndChangesNothing() async throws {
        let s = try await store()
        do {
            try await AccountManager(store: s).recordGrant(accountID: "a", granted: contacts, enabling: [.contacts])
            XCTFail("expected gmailAccessNotGranted")
        } catch let e as AccountManager.AccountError { XCTAssertEqual(e, .gmailAccessNotGranted) }
        let a = try await s.account(id: "a")
        XCTAssertEqual(a?.services, [])
        XCTAssertEqual(a?.grantedScopeSet, [])
    }

    /// A reply with no `scope` field says nothing about the grant: it is not a refusal, the grant
    /// already recorded stays, and the chosen services still switch on.
    func testAReplyThatDoesNotSayRecordsNoGrantAndStillSwitchesOn() async throws {
        let s = try await store()
        let m = AccountManager(store: s)
        try await m.recordGrant(accountID: "a", granted: gmail + contacts, enabling: [])
        try await m.recordGrant(accountID: "a", granted: nil, enabling: [.calendar])
        let a = try await s.account(id: "a")
        XCTAssertEqual(a?.services, [.calendar])
        XCTAssertEqual(a?.grantedScopeSet, Set(gmail + contacts), "the earlier grant is unchanged")
    }

    /// The check made BEFORE the mailbox is confirmed: refuse only a grant that says it lacks Gmail.
    func testRefusesGmailOnlyWhenTheGrantSaysGmailIsMissing() {
        XCTAssertTrue(AccountManager.refusesGmail(contacts))
        XCTAssertTrue(AccountManager.refusesGmail([]))
        XCTAssertTrue(AccountManager.refusesGmail(Array(gmail.dropFirst()) + contacts), "partial Gmail is refused")
        XCTAssertFalse(AccountManager.refusesGmail(gmail))
        XCTAssertFalse(AccountManager.refusesGmail(gmail + contacts))
        XCTAssertFalse(AccountManager.refusesGmail(nil), "a reply that did not say is not a refusal")
    }

    func testEnablingAddsToWhatWasOn() async throws {
        let s = try await store()
        let m = AccountManager(store: s)
        try await m.recordGrant(accountID: "a", granted: gmail + contacts, enabling: [.contacts])
        try await m.recordGrant(accountID: "a", granted: gmail + contacts + AccountServices.scopes(for: .calendar), enabling: [.calendar])
        let services = try await s.account(id: "a")?.services
        XCTAssertEqual(services, [.contacts, .calendar])
    }

    /// Review Focus 3: signing in again must not drop the services already on.
    func testSigningInAgainAsksForGmailPlusTheServicesOn() async throws {
        let s = try await store()
        try await s.setEnabledServices(id: "a", [.calendar])
        let scopes = try await AccountManager(store: s).scopesForSignIn(accountID: "a")
        XCTAssertEqual(scopes, AccountServices.requestedScopes([.calendar]))
        let none = try await AccountManager(store: s).scopesForSignIn(accountID: "b")
        XCTAssertEqual(none, gmail + AccountServices.identityScopes)
    }

    /// The two spellings of Gmail's scopes (GmailAPI cannot import MailStore) must agree.
    func testServiceScopesAgree() {
        XCTAssertEqual(GoogleOAuth.defaultScopes, AccountServices.gmailScopes + AccountServices.identityScopes)
    }

    // MARK: a sign-in SETS the services it chose (GRE-383 final review)

    /// Signing in again from onboarding shows every switch, so its choice replaces what was on: a
    /// service switched off there goes off, rather than staying on and reading "not granted".
    func testASignInSetsTheChosenServicesRatherThanAddingToThem() async throws {
        let s = try await store()
        let m = AccountManager(store: s)
        try await s.setEnabledServices(id: "a", [.contacts, .calendar])
        try await m.recordSignIn(accountID: "a", granted: gmail + contacts, chosen: [.contacts])
        let a = try await s.account(id: "a")
        XCTAssertEqual(a?.services, [.contacts])
        XCTAssertEqual(a?.grantedScopeSet, Set(gmail + contacts))
        let b = try await s.account(id: "b")
        XCTAssertEqual(b?.services, [], "the other account is untouched")
    }

    func testASignInWithoutGmailIsRefusedAndChangesNothing() async throws {
        let s = try await store()
        try await s.setEnabledServices(id: "a", [.calendar])
        do {
            try await AccountManager(store: s).recordSignIn(accountID: "a", granted: contacts, chosen: [])
            XCTFail("expected gmailAccessNotGranted")
        } catch let e as AccountManager.AccountError { XCTAssertEqual(e, .gmailAccessNotGranted) }
        let a = try await s.account(id: "a")
        XCTAssertEqual(a?.services, [.calendar])
    }

    /// Google's permission boxes start unticked (review 2026-12-18, accounts #1), so "leave them ticked" told
    /// nobody what to do.
    func testTheMissingGmailAccessMessageSaysToTickTheBoxes() {
        let text = AccountManager.AccountError.gmailAccessNotGranted.errorDescription ?? ""
        XCTAssertTrue(text.contains("tick every Gmail box"), text)
        XCTAssertFalse(text.contains("leave"), text)
    }
}
