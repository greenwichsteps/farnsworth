import XCTest
import GRDB
@testable import MailStore

/// GRE-384: the account's Description, Categorized Inbox choices and whether the Account Added sheet
/// has been confirmed. Two accounts throughout: a write that lands on the wrong row is the defect.
final class AccountSetupStoreTests: XCTestCase {
    private func twoAccounts() async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertAccount(Account(id: Account.migratedID, email: "a@example.com", sortIndex: 0))
        try await s.upsertAccount(Account(id: "second", email: "b@example.com", sortIndex: 1))
        return s
    }

    func testANewAccountIsUncategorizedWithEveryTabReadyAndNoNickname() async throws {
        let s = try await twoAccounts()
        let a = try await s.account(id: "second")
        XCTAssertEqual(a?.categorizedInbox, false)
        XCTAssertEqual(a?.splitCategories, [.social, .promotions, .updates, .forums])
        XCTAssertNil(a?.nickname)
        XCTAssertNil(a?.setupCompletedAt)
        XCTAssertEqual(a?.title, "b@example.com")
    }

    func testSavingSetupWritesOnlyThatAccount() async throws {
        let s = try await twoAccounts()
        try await s.saveAccountSetup(id: "second", nickname: "Personal", categorizedInbox: true,
                                     splitCategories: [.promotions],
                                     completedAt: Date(timeIntervalSince1970: 100))
        let second = try await s.account(id: "second")
        XCTAssertEqual(second?.nickname, "Personal")
        XCTAssertEqual(second?.title, "Personal")
        XCTAssertEqual(second?.categorizedInbox, true)
        XCTAssertEqual(second?.splitCategories, [.promotions])
        XCTAssertEqual(second?.setupCompletedAt, Date(timeIntervalSince1970: 100))
        let first = try await s.account(id: Account.migratedID)
        XCTAssertNil(first?.nickname)
        XCTAssertEqual(first?.categorizedInbox, false)
        XCTAssertNil(first?.setupCompletedAt, "saving one account's setup completed the other's")
    }

    /// The field is prefilled with the address, so leaving it alone must not store a nickname.
    func testABlankNicknameOrOneEqualToTheAddressIsStoredAsNone() async throws {
        let s = try await twoAccounts()
        for raw in ["", "   ", "B@Example.com", " b@example.com "] {
            try await s.saveAccountSetup(id: "second", nickname: raw, categorizedInbox: false,
                                         splitCategories: [], completedAt: Date())
            let stored = try await s.account(id: "second")
            XCTAssertNil(stored?.nickname, "\(raw.debugDescription) was stored as a nickname")
        }
        try await s.saveAccountSetup(id: "second", nickname: "  Work  ", categorizedInbox: false,
                                     splitCategories: [], completedAt: Date())
        let trimmed = try await s.account(id: "second")
        XCTAssertEqual(trimmed?.nickname, "Work")
    }

    /// Editing later from Settings saves again; the first confirmation is the one that counts.
    func testSetupKeepsItsFirstCompletionTime() async throws {
        let s = try await twoAccounts()
        try await s.saveAccountSetup(id: "second", nickname: nil, categorizedInbox: false,
                                     splitCategories: [], completedAt: Date(timeIntervalSince1970: 100))
        try await s.saveAccountSetup(id: "second", nickname: nil, categorizedInbox: true,
                                     splitCategories: [.social], completedAt: Date(timeIntervalSince1970: 900))
        let stored = try await s.account(id: "second")
        XCTAssertEqual(stored?.setupCompletedAt, Date(timeIntervalSince1970: 100))
        XCTAssertEqual(stored?.categorizedInbox, true)
    }

    /// Primary is what remains of the Inbox, not a tab that can be split out of it.
    func testPrimaryIsNeverStoredAsASplitCategory() async throws {
        let s = try await twoAccounts()
        try await s.saveAccountSetup(id: "second", nickname: nil, categorizedInbox: true,
                                     splitCategories: [.primary, .forums, .social], completedAt: Date())
        let stored = try await s.account(id: "second")
        XCTAssertEqual(stored?.splitCategories, [.social, .forums])
        XCTAssertEqual(stored?.inboxCategories, "social,forums", "stored out of Gmail's tab order")
    }

    /// An address is what the sheet shows, and every real sign-in resolves it before the mailbox opens.
    func testOnlyAccountsWithAnAddressAndNoCompletedSetupAwaitSetup() async throws {
        let s = try await twoAccounts()
        try await s.upsertAccount(Account(id: "unresolved", email: nil, sortIndex: 2))
        let before = try await s.accountsAwaitingSetup().map(\.id)
        XCTAssertEqual(before, [Account.migratedID, "second"])
        try await s.saveAccountSetup(id: Account.migratedID, nickname: nil, categorizedInbox: false,
                                     splitCategories: [], completedAt: Date())
        let after = try await s.accountsAwaitingSetup().map(\.id)
        XCTAssertEqual(after, ["second"])
    }

    /// The founder's two accounts both have sync cursors and must not be asked anything after the
    /// upgrade; a fresh install's `primary` row, inserted before anyone signs in, has none and must be.
    func testTheUpgradeMarksSyncedAccountsSetUpAndLeavesAFreshInstallWaiting() throws {
        let queue = try DatabaseQueue()
        try MailStore.migrator.migrate(queue, upTo: "addBackfillCompletedAt")
        try queue.write { db in
            try db.execute(sql: "UPDATE account SET email = 'a@example.com' WHERE id = ?",
                           arguments: [Account.migratedID])
            try db.execute(sql: """
                INSERT INTO account (id, email, addedAt, sortIndex) VALUES ('second', 'b@example.com', ?, 1)
                """, arguments: [Date()])
            try db.execute(sql: "INSERT INTO sync_state (accountId, historyId) VALUES (?, '5')",
                           arguments: [Account.migratedID])
        }

        try MailStore.migrator.migrate(queue)   // the upgrade under test

        try queue.read { db in
            let synced = try Account.fetchOne(db, key: Account.migratedID)
            let fresh = try Account.fetchOne(db, key: "second")
            XCTAssertNotNil(synced?.setupCompletedAt, "an account already in use was asked to set up again")
            XCTAssertNil(fresh?.setupCompletedAt, "an account that never synced skipped its setup")
            XCTAssertEqual(synced?.categorizedInbox, false)
            XCTAssertEqual(synced?.inboxCategories, Account.defaultInboxCategories)
            XCTAssertNil(synced?.nickname)
        }
    }
}
