import XCTest
import GRDB
@testable import MailStore

/// GRE-383: which Google services an account has switched on and what Google granted. Two accounts
/// throughout: a write that lands on the wrong row is the defect.
final class AccountServicesTests: XCTestCase {
    private let contactsScopes: Set<String> = [
        "https://www.googleapis.com/auth/contacts.readonly",
        "https://www.googleapis.com/auth/contacts.other.readonly",
        "https://www.googleapis.com/auth/directory.readonly",
    ]

    private func twoAccounts() async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertAccount(Account(id: Account.migratedID, email: "a@example.com", sortIndex: 0))
        try await s.upsertAccount(Account(id: "second", email: "b@example.com", sortIndex: 1))
        return s
    }

    func testRequestedScopesAreGmailFirstThenEachServiceOnce() {
        XCTAssertEqual(AccountServices.requestedScopes([]), AccountServices.gmailScopes + AccountServices.identityScopes)
        let both = AccountServices.requestedScopes([.calendar, .contacts])
        XCTAssertEqual(Array(both.prefix(3)), AccountServices.gmailScopes)
        XCTAssertEqual(Set(both), Set(AccountServices.gmailScopes).union(AccountServices.identityScopes).union(contactsScopes)
            .union(["https://www.googleapis.com/auth/calendar.events.owned"]))
        XCTAssertEqual(both.count, Set(both).count, "no scope twice")
    }

    func testIdentityScopesAreOpenIDAndEmailAndComeLast() {
        XCTAssertEqual(AccountServices.identityScopes, ["openid", "https://www.googleapis.com/auth/userinfo.email"])
        XCTAssertEqual(Array(AccountServices.requestedScopes([]).suffix(2)), AccountServices.identityScopes)
        XCTAssertEqual(Array(AccountServices.requestedScopes([.calendar, .contacts]).suffix(2)), AccountServices.identityScopes)
    }

    func testGrantsIdentityNeedsBothScopes() {
        let both = Set(AccountServices.identityScopes)
        XCTAssertTrue(AccountServices.grantsIdentity(both))
        XCTAssertFalse(AccountServices.grantsIdentity(both.subtracting(["openid"])))
        XCTAssertFalse(AccountServices.grantsIdentity(both.subtracting(["https://www.googleapis.com/auth/userinfo.email"])))
        XCTAssertFalse(AccountServices.grantsIdentity(Set(AccountServices.gmailScopes)))
    }

    func testGmailIsGrantedOnlyWithAllThreeScopes() {
        let all = Set(AccountServices.gmailScopes)
        XCTAssertTrue(AccountServices.grantsGmail(all))
        XCTAssertFalse(AccountServices.grantsGmail(all.subtracting(["https://www.googleapis.com/auth/gmail.modify"])))
    }

    func testAServiceIsUsableOnlyWhenSwitchedOnAndEveryScopeGranted() {
        var a = Account(id: "x", email: "x@example.com")
        a.services = [.contacts]
        a.grantedScopes = (AccountServices.gmailScopes + Array(contactsScopes)).joined(separator: " ")
        XCTAssertTrue(AccountServices.isUsable(.contacts, account: a))
        XCTAssertFalse(AccountServices.isUsable(.calendar, account: a), "not switched on")
        a.grantedScopes = AccountServices.gmailScopes.joined(separator: " ")
            + " https://www.googleapis.com/auth/contacts.readonly"
        XCTAssertFalse(AccountServices.isUsable(.contacts, account: a), "a partial grant is not a grant")
    }

    func testANewAndAMigratedAccountHaveNoServicesAndNoGrant() async throws {
        let s = try await twoAccounts()
        let a = try await s.account(id: "second")
        XCTAssertEqual(a?.services, [])
        XCTAssertEqual(a?.grantedScopeSet, [])
    }

    func testSettersWriteOnlyTheNamedAccount() async throws {
        let s = try await twoAccounts()
        try await s.setEnabledServices(id: "second", [.calendar])
        try await s.setGrantedScopes(id: "second", AccountServices.gmailScopes)
        let second = try await s.account(id: "second")
        let first = try await s.account(id: Account.migratedID)
        XCTAssertEqual(second?.services, [.calendar])
        XCTAssertEqual(second?.grantedScopeSet, Set(AccountServices.gmailScopes))
        XCTAssertEqual(first?.services, [])
        XCTAssertEqual(first?.grantedScopeSet, [])
    }

    /// The migration runs over rows that already exist: stop the migrator one step short, insert, then finish.
    func testTheMigrationLeavesExistingAccountsWithNoServicesOrGrantAndTheyStillLoad() async throws {
        let q = try DatabaseQueue()
        try MailStore.migrator.migrate(q, upTo: "addReplyHeaders")
        try await q.write { db in
            try db.execute(sql: "INSERT INTO account (id, email, addedAt, sortIndex) VALUES ('old', 'old@example.com', ?, 1)",
                           arguments: [Date()])
        }
        let s = try MailStore(q)
        let old = try await s.account(id: "old")
        XCTAssertEqual(old?.email, "old@example.com")
        XCTAssertEqual(old?.services, [])
        XCTAssertEqual(old?.grantedScopeSet, [])
        let primary = try await s.account(id: Account.migratedID)
        XCTAssertEqual(primary?.services, [])
    }

    func testSetServiceChangesOnlyThatServiceOnThatAccount() async throws {
        let s = try await twoAccounts()
        try await s.setEnabledServices(id: "second", [.contacts])
        try await s.setService(id: "second", .calendar, enabled: true)
        var second = try await s.account(id: "second")
        XCTAssertEqual(second?.services, [.contacts, .calendar])
        try await s.setService(id: "second", .contacts, enabled: false)
        second = try await s.account(id: "second")
        XCTAssertEqual(second?.services, [.calendar], "the other service stays as it was")
        try await s.setService(id: "second", .contacts, enabled: false)
        second = try await s.account(id: "second")
        XCTAssertEqual(second?.services, [.calendar], "switching off an off service changes nothing")
        let primary = try await s.account(id: Account.migratedID)
        XCTAssertEqual(primary?.services, [], "the other account is untouched")
    }

    // MARK: GRE-383 final review fixes

    /// A sign-in's choice is the whole choice: services it left off go off, .
    func testAChosenSetReplacesTheServices() async throws {
        let s = try await twoAccounts()
        try await s.setEnabledServices(id: "second", [.contacts, .calendar])
        try await s.setServicesChosen(id: "second", [.calendar], at: Date(timeIntervalSince1970: 100))
        var second = try await s.account(id: "second")
        XCTAssertEqual(second?.services, [.calendar], "chosen, not added to what was on")
        try await s.setServicesChosen(id: "second", [], at: Date(timeIntervalSince1970: 200))
        second = try await s.account(id: "second")
        XCTAssertEqual(second?.services, [])
        let primary = try await s.account(id: Account.migratedID)
        XCTAssertEqual(primary?.services, [])
        XCTAssertEqual(primary?.services, [], "the other account is untouched")
    }

    /// What a sign-in screen starts with: all on for a new account; the account's own
    /// switches for an existing one (a sign-in again must not switch back on what the user switched off).
    func testTheSignInScreenStartsFromTheAccountsOwnChoiceOnceItHasOne() {
        let all = Set(GoogleService.allCases)
        XCTAssertEqual(AccountServices.initialChoices(for: nil), all, "no row yet")
        XCTAssertEqual(AccountServices.initialChoices(for: Account(id: "x")), all, "no address: never signed in")
        var chose = Account(id: "y", email: "y@example.com")
        chose.services = [.calendar]
        XCTAssertEqual(AccountServices.initialChoices(for: chose), [.calendar])
        var declined = Account(id: "z", email: "z@example.com")
        XCTAssertEqual(AccountServices.initialChoices(for: declined), [], "chose none")
    }

    /// Every refresh reports the grant; an unchanged one must not rewrite the row (Minor 9).
    func testAnUnchangedGrantWritesNothing() async throws {
        let s = try await twoAccounts()
        try await s.setGrantedScopes(id: "second", AccountServices.gmailScopes)
        let before = try await s.dbWriter.read { $0.totalChangesCount }
        try await s.setGrantedScopes(id: "second", AccountServices.gmailScopes)
        let after = try await s.dbWriter.read { $0.totalChangesCount }
        XCTAssertEqual(after, before, "the same grant again changed a row")
        try await s.setGrantedScopes(id: "second", AccountServices.requestedScopes([.calendar]))
        let changed = try await s.dbWriter.read { $0.totalChangesCount }
        XCTAssertGreaterThan(changed, after, "a different grant is still written")
        let second = try await s.account(id: "second")
        XCTAssertEqual(second?.grantedScopeSet, Set(AccountServices.requestedScopes([.calendar])))
    }
}
