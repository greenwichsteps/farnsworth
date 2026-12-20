import XCTest
import GRDB
@testable import MailStore

/// GRE-381: the per-account contact cache. Two accounts throughout: a write or delete that lands on the
/// wrong account or source is the defect.
final class ContactStoreTests: XCTestCase {
    private let a = Account.migratedID
    private let b = "second"
    private let t0 = Date(timeIntervalSince1970: 1_000)

    private func twoAccounts() async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertAccount(Account(id: a, email: "a@example.com", sortIndex: 0))
        try await s.upsertAccount(Account(id: b, email: "b@example.com", sortIndex: 1))
        for id in [a, b] { try await s.makeContactsUsable(id) }
        return s
    }

    private func person(_ rn: String, _ name: String?, _ emails: [String], photo: String? = nil,
                        deleted: Bool = false) -> ContactPerson {
        ContactPerson(resourceName: rn, name: name, emails: emails, photoURL: photo, deleted: deleted)
    }

    private func seed(_ s: MailStore) async throws {
        for acct in [a, b] {
            try await s.applyContacts(accountId: acct, source: "contacts",
                                      people: [person("people/1", "One", ["one@x.com"])],
                                      full: true, syncToken: "tok-\(acct)", at: t0)
            try await s.applyContacts(accountId: acct, source: "other",
                                      people: [person("otherContacts/9", "Nine", ["nine@x.com"])],
                                      full: true, syncToken: nil, at: t0)
        }
    }

    func testFullApplyReplacesOnlyThatAccountAndSource() async throws {
        let s = try await twoAccounts()
        try await seed(s)
        try await s.applyContacts(accountId: a, source: "contacts",
                                  people: [person("people/2", "Two", ["two@x.com"])],
                                  full: true, syncToken: "new", at: t0)
        let rows = try await s.contacts(accountIds: [a, b])
        XCTAssertEqual(Set(rows.map { "\($0.accountId)/\($0.source)/\($0.address)" }), [
            "\(a)/contacts/two@x.com", "\(a)/other/nine@x.com",
            "\(b)/contacts/one@x.com", "\(b)/other/nine@x.com",
        ])
    }

    func testIncrementalUpsertsAndDeletesByResourceName() async throws {
        let s = try await twoAccounts()
        try await s.applyContacts(accountId: a, source: "contacts", people: [
            person("people/1", "One", ["old@x.com"]), person("people/2", "Two", ["two@x.com"]),
        ], full: true, syncToken: "t1", at: t0)
        try await s.applyContacts(accountId: a, source: "contacts", people: [
            person("people/1", "Uno", ["new@x.com"]),          // changed email replaces the old row
            person("people/2", nil, [], deleted: true),
            person("people/3", "Three", ["three@x.com"]),
        ], full: false, syncToken: "t2", at: t0)
        let rows = try await s.contacts(accountIds: [a])
        XCTAssertEqual(rows.map(\.address), ["new@x.com", "three@x.com"])
        XCTAssertEqual(rows.first?.name, "Uno")
    }

    func testAPersonWithThreeEmailsIsThreeRowsAndNoEmailsWritesNothing() async throws {
        let s = try await twoAccounts()
        try await s.applyContacts(accountId: a, source: "contacts", people: [
            person("people/1", "One", ["a@x.com", "b@x.com", "c@x.com"], photo: "https://p/1"),
            person("people/2", "Empty", []),
        ], full: true, syncToken: nil, at: t0)
        let rows = try await s.contacts(accountIds: [a])
        XCTAssertEqual(rows.count, 3)
        XCTAssertEqual(Set(rows.map(\.resourceName)), ["people/1"])
        XCTAssertEqual(rows.first?.photoURL, "https://p/1")
    }

    func testAddressesAreLowercased() async throws {
        let s = try await twoAccounts()
        try await s.applyContacts(accountId: a, source: "contacts",
                                  people: [person("people/1", "One", ["Mixed.Case@X.COM"])],
                                  full: true, syncToken: nil, at: t0)
        let rows = try await s.contacts(accountIds: [a])
        XCTAssertEqual(rows.map(\.address), ["mixed.case@x.com"])
    }

    func testSyncTokenAndRefreshedAtAreStoredPerAccountAndSource() async throws {
        let s = try await twoAccounts()
        try await seed(s)
        let st = try await s.contactSyncState(accountId: a, source: "contacts")
        XCTAssertEqual(st?.syncToken, "tok-\(a)")
        XCTAssertEqual(st?.refreshedAt, t0)
        let other = try await s.contactSyncState(accountId: b, source: "other")
        XCTAssertNil(other?.syncToken)
        let none = try await s.contactSyncState(accountId: a, source: "directory")
        XCTAssertNil(none)
        let later = Date(timeIntervalSince1970: 5_000)
        try await s.applyContacts(accountId: a, source: "contacts", people: [], full: false,
                                  syncToken: "t9", at: later)
        let updated = try await s.contactSyncState(accountId: a, source: "contacts")
        XCTAssertEqual(updated?.syncToken, "t9")
        XCTAssertEqual(updated?.refreshedAt, later)
    }

    func testContactsReturnsOnlyTheRequestedAccounts() async throws {
        let s = try await twoAccounts()
        try await seed(s)
        let onlyB = try await s.contacts(accountIds: [b])
        XCTAssertEqual(Set(onlyB.map(\.accountId)), [b])
        let none = try await s.contacts(accountIds: [])
        XCTAssertTrue(none.isEmpty)
    }

    func testDeleteContactsClearsRowsAndSyncStateOfOneAccountOnly() async throws {
        let s = try await twoAccounts()
        try await seed(s)
        try await s.deleteContacts(accountId: a)
        let rows = try await s.contacts(accountIds: [a, b])
        XCTAssertEqual(Set(rows.map(\.accountId)), [b])
        let gone = try await s.contactSyncState(accountId: a, source: "contacts")
        XCTAssertNil(gone)
        let kept = try await s.contactSyncState(accountId: b, source: "contacts")
        XCTAssertNotNil(kept)
    }

    func testRemovingAnAccountCascadesBothTables() async throws {
        let s = try await twoAccounts()
        try await seed(s)
        try await s.removeAccount(id: b)
        let rows = try await s.contacts(accountIds: [a, b])
        XCTAssertEqual(Set(rows.map(\.accountId)), [a])
        let gone = try await s.contactSyncState(accountId: b, source: "contacts")
        XCTAssertNil(gone)
        let kept = try await s.contactSyncState(accountId: a, source: "contacts")
        XCTAssertNotNil(kept)
    }

    func testSwitchingContactsOffDeletesThatAccountsContactsOnly() async throws {
        let s = try await twoAccounts()
        try await seed(s)
        try await s.setService(id: a, .contacts, enabled: true)
        try await s.setService(id: a, .calendar, enabled: false)
        let afterCalendar = try await s.contacts(accountIds: [a])
        XCTAssertFalse(afterCalendar.isEmpty, "turning Calendar off keeps contacts")
        try await s.setService(id: a, .contacts, enabled: false)
        let rows = try await s.contacts(accountIds: [a, b])
        XCTAssertEqual(Set(rows.map(\.accountId)), [b])
        let state = try await s.contactSyncState(accountId: a, source: "contacts")
        XCTAssertNil(state)
    }

    func testSetServicesChosenWithoutContactsDeletesThemAndWithContactsKeepsThem() async throws {
        let s = try await twoAccounts()
        try await seed(s)
        try await s.setServicesChosen(id: a, [.contacts, .calendar], at: t0)
        let kept = try await s.contacts(accountIds: [a])
        XCTAssertFalse(kept.isEmpty)
        try await s.setServicesChosen(id: a, [.calendar], at: t0)
        let rows = try await s.contacts(accountIds: [a, b])
        XCTAssertEqual(Set(rows.map(\.accountId)), [b])
        let state = try await s.contactSyncState(accountId: a, source: "other")
        XCTAssertNil(state)
    }

    func testLosingTheContactsGrantDeletesOnlyThatAccountsContacts() async throws {
        let s = try await twoAccounts()
        try await seed(s)
        let kept = AccountServices.gmailScopes
        try await s.setGrantedScopes(id: a, kept)
        let rows = try await s.contacts(accountIds: [a, b])
        XCTAssertTrue(rows.filter { $0.accountId == a }.isEmpty)
        XCTAssertFalse(rows.filter { $0.accountId == b }.isEmpty)
        let state = try await s.contactSyncState(accountId: a, source: "contacts")
        XCTAssertNil(state)
        let other = try await s.contactSyncState(accountId: b, source: "contacts")
        XCTAssertNotNil(other)
    }

    /// Final review: the app reloads photos when a grant change dropped contacts, so the answer must
    /// be true then and only then.
    func testSetGrantedScopesSaysWhetherItDroppedContacts() async throws {
        let s = try await twoAccounts()
        try await seed(s)
        let account = try await s.account(id: a)
        let unchanged = try await s.setGrantedScopes(id: a, Array(account!.grantedScopeSet))
        XCTAssertFalse(unchanged)
        let gained = try await s.setGrantedScopes(id: a, Array(account!.grantedScopeSet) + ["https://www.googleapis.com/auth/calendar.readonly"])
        XCTAssertFalse(gained, "a wider grant still covers Contacts")
        let lost = try await s.setGrantedScopes(id: a, AccountServices.gmailScopes)
        XCTAssertTrue(lost)
        let again = try await s.setGrantedScopes(id: a, AccountServices.gmailScopes + ["x"])
        XCTAssertFalse(again, "nothing left to drop")
        let missing = try await s.setGrantedScopes(id: "nobody", AccountServices.gmailScopes)
        XCTAssertFalse(missing)
    }

    func testAnUnchangedGrantKeepsContacts() async throws {
        let s = try await twoAccounts()
        try await seed(s)
        let account = try await s.account(id: a)
        try await s.setGrantedScopes(id: a, Array(account!.grantedScopeSet))
        let rows = try await s.contacts(accountIds: [a])
        XCTAssertFalse(rows.isEmpty)
    }

    /// The refresh loop's due date (GRE-381): the OLDEST source's stamp, per account, nil when none.
    func testContactsRefreshedAtIsTheOldestSourcePerAccount() async throws {
        let s = try await twoAccounts()
        let missing = try await s.contactsRefreshedAt(accountId: a)
        XCTAssertNil(missing)
        try await s.applyContacts(accountId: a, source: "contacts", people: [], full: true,
                                  syncToken: nil, at: t0.addingTimeInterval(100))
        try await s.applyContacts(accountId: a, source: "other", people: [], full: true,
                                  syncToken: nil, at: t0)
        try await s.applyContacts(accountId: b, source: "contacts", people: [], full: true,
                                  syncToken: nil, at: t0.addingTimeInterval(500))
        let forA = try await s.contactsRefreshedAt(accountId: a)
        let forB = try await s.contactsRefreshedAt(accountId: b)
        XCTAssertEqual(forA, t0)
        XCTAssertEqual(forB, t0.addingTimeInterval(500))
    }
}

extension MailStore {
    /// Contacts switched on and every scope granted, so `applyContacts` will write.
    func makeContactsUsable(_ id: String) async throws {
        try await setEnabledServices(id: id, [.contacts])
        try await setGrantedScopes(id: id, AccountServices.gmailScopes + AccountServices.scopes(for: .contacts))
    }
}

final class ContactApplyGuardTests: XCTestCase {
    private func store() async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertAccount(Account(id: "x", email: "x@example.com", sortIndex: 0))
        return s
    }
    private let p = ContactPerson(resourceName: "people/1", name: "One", emails: ["one@x.com"],
                                  photoURL: nil, deleted: false)

    func testAnApplyForAnAccountWithContactsOffWritesNothing() async throws {
        let s = try await store()
        let wrote = try await s.applyContacts(accountId: "x", source: "contacts", people: [p], full: true,
                                              syncToken: "t", at: Date())
        XCTAssertFalse(wrote)
        let rows = try await s.contacts(accountIds: ["x"])
        XCTAssertTrue(rows.isEmpty)
        let st = try await s.contactSyncState(accountId: "x", source: "contacts")
        XCTAssertNil(st)
    }

    func testAnApplyWithoutTheGrantWritesNothing() async throws {
        let s = try await store()
        try await s.setEnabledServices(id: "x", [.contacts])   // on, but nothing granted
        let wrote = try await s.applyContacts(accountId: "x", source: "contacts", people: [p], full: true,
                                              syncToken: nil, at: Date())
        XCTAssertFalse(wrote)
    }

    func testAnApplyForARemovedAccountReturnsFalseWithoutThrowing() async throws {
        let s = try await store()
        let wrote = try await s.applyContacts(accountId: "gone", source: "contacts", people: [p], full: true,
                                              syncToken: nil, at: Date())
        XCTAssertFalse(wrote)
    }

    func testAnApplyForAUsableAccountReturnsTrue() async throws {
        let s = try await store()
        try await s.makeContactsUsable("x")
        let wrote = try await s.applyContacts(accountId: "x", source: "contacts", people: [p], full: true,
                                              syncToken: nil, at: Date())
        XCTAssertTrue(wrote)
    }

    func testSetEnabledServicesWithoutContactsDeletesThemAndWithContactsKeepsThem() async throws {
        let s = try await store()
        try await s.makeContactsUsable("x")
        try await s.applyContacts(accountId: "x", source: "contacts", people: [p], full: true,
                                  syncToken: "t", at: Date())
        try await s.setEnabledServices(id: "x", [.contacts, .calendar])
        let kept = try await s.contacts(accountIds: ["x"])
        XCTAssertEqual(kept.count, 1)
        try await s.setEnabledServices(id: "x", [.calendar])
        let rows = try await s.contacts(accountIds: ["x"])
        XCTAssertTrue(rows.isEmpty)
        let st = try await s.contactSyncState(accountId: "x", source: "contacts")
        XCTAssertNil(st)
    }
}
