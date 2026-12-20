import XCTest
import GRDB
@testable import MailStore

/// GRE-205: removing an account, ordering accounts, and asking which ones have never synced.
///
/// Every test here uses TWO accounts on purpose. A fixture holding only `Account.migratedID` passes
/// identically with the scoping deleted, which is the failure this repo has recorded four times.
final class AccountLifecycleTests: XCTestCase {

    /// One account with a row in every table that hangs off it, so a removal test can prove the whole
    /// subtree goes and the other account's subtree stays.
    private func seed(_ store: MailStore, account id: String, sortIndex: Int) async throws {
        try await store.upsertAccount(Account(id: id, email: "\(id)@example.com", sortIndex: sortIndex))
        try await store.upsertLabels([
            Label(id: "INBOX", name: "Inbox", type: "system", accountId: id),
            Label(id: "L-\(id)", name: "Mercury", type: "user", bgColor: "#8e63ce", accountId: id),
        ])
        try await store.upsertThreads([Thread(id: "t-\(id)", accountId: id)])
        try await store.upsertMessages([
            Message(id: "m-\(id)", threadId: "t-\(id)", sender: "a@x.com", subject: "S",
                    internalDate: Date(timeIntervalSince1970: 1_000), accountId: id),
        ])
        try await store.upsertMessageLabels([MessageLabel(messageId: "m-\(id)", labelId: "INBOX", accountId: id)])
        try await store.setBody(MessageBody(messageId: "m-\(id)", plain: "body", accountId: id),
                                messageID: "m-\(id)")
        try await store.upsertAttachment(Attachment(id: "att-\(id)", messageId: "m-\(id)", accountId: id))
        try await store.upsertInlineImage(InlineImage(messageId: "m-\(id)", contentId: "cid-\(id)",
                                                      mimeType: "image/png", filePath: "/tmp/\(id).png",
                                                      accountId: id))
        try await store.upsertDraft(Draft(id: "d-\(id)", messageId: "m-\(id)", accountId: id))
        try await store.setSyncState(SyncState(historyId: "100", accountId: id))
        // send_outbox predates `account` and carries no foreign key to it (see removeAccount's doc
        // comment), so it needs its own explicit delete and its own seeded row here, or the
        // schema-driven sweep below discovers the table and finds zero rows on both sides either way.
        try await store.insertOutbox(OutboxEntry(id: "ob-\(id)", draftId: nil, threadId: "t-\(id)",
                                                  toSummary: "a@x.com", subject: "S", status: "queued",
                                                  attempts: 0, lastError: nil,
                                                  createdAt: Date(timeIntervalSince1970: 1_000),
                                                  accountId: id))
        // pending_mutation is the fourth table the sweep discovers on its own; it needs a seeded row
        // for the same reason send_outbox does. Verified (task-1-report.md fix round 2): unlike
        // send_outbox, this one DOES cascade on its own through its composite FK to message, which
        // cascades through message's FK to thread, which cascades through thread's FK to account. No
        // explicit DELETE was added to removeAccount for this table; the seed below is what lets the
        // sweep actually prove that chain rather than comparing 0 against 0.
        try await store.enqueueMutation(PendingMutation(id: "pm-\(id)", messageId: "m-\(id)",
                                                        addLabelIDs: ["INBOX"], removeLabelIDs: [],
                                                        createdAt: Date(timeIntervalSince1970: 1_000),
                                                        accountId: id))
        try await store.makeContactsUsable(id)
        // GRE-381: the contact cache and its token row cascade from `account`; seeded so the sweep proves it.
        try await store.applyContacts(accountId: id, source: "contacts",
                                      people: [ContactPerson(resourceName: "people/\(id)", name: "C",
                                                             emails: ["c-\(id)@x.com"], photoURL: nil, deleted: false)],
                                      full: true, syncToken: "tok", at: Date(timeIntervalSince1970: 1_000))
        // A discovered table with nothing seeded sweeps green in both directions and proves nothing,
        // which is exactly the send_outbox and pending_mutation gaps found in review. Fail loudly here
        // instead of quietly passing a vacuous comparison three call sites away.
        try await assertFixtureCoversEveryScopedTable(store, account: id)
    }

    /// Every table the schema sweep will check must already hold a row for the account just seeded,
    /// or `testRemovingAnAccountTakesItsWholeSubtreeAndLeavesTheOtherAccountIntact` compares 0 against
    /// 0 for that table and its assertions pass without ever exercising it.
    private func assertFixtureCoversEveryScopedTable(_ store: MailStore, account id: String,
                                                       file: StaticString = #filePath,
                                                       line: UInt = #line) async throws {
        let tables = try await accountScopedTables(store)
        for table in tables {
            let count = try await rowCount(store, table: table, account: id)
            XCTAssertGreaterThan(count, 0,
                "\(table) has no seeded row for \(id); the schema sweep cannot exercise it",
                file: file, line: line)
        }
    }

    private func twoAccountStore() async throws -> MailStore {
        let store = try MailStore()
        try await seed(store, account: Account.migratedID, sortIndex: 0)
        try await seed(store, account: "second", sortIndex: 1)
        return store
    }

    /// Every table carrying an `accountId` column, read from the SCHEMA rather than hand-listed, so a
    /// table added later is covered here without anyone remembering to update this test.
    private func accountScopedTables(_ store: MailStore) async throws -> [String] {
        try await store.dbWriter.read { db in
            try String.fetchAll(db, sql: """
                SELECT m.name FROM sqlite_master m
                JOIN pragma_table_info(m.name) p
                WHERE m.type = 'table' AND p.name = 'accountId'
                ORDER BY m.name
                """)
        }
    }

    private func rowCount(_ store: MailStore, table: String, account: String) async throws -> Int {
        try await store.dbWriter.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM \(table) WHERE accountId = ?",
                             arguments: [account]) ?? 0
        }
    }

    // MARK: removeAccount

    func testRemovingAnAccountTakesItsWholeSubtreeAndLeavesTheOtherAccountIntact() async throws {
        let store = try await twoAccountStore()
        let tables = try await accountScopedTables(store)
        XCTAssertGreaterThan(tables.count, 5, "the schema sweep found almost nothing, so it proves nothing")

        var before: [String: Int] = [:]
        for table in tables { before[table] = try await rowCount(store, table: table, account: Account.migratedID) }

        try await store.removeAccount(id: "second")

        for table in tables {
            let orphaned = try await rowCount(store, table: table, account: "second")
            XCTAssertEqual(orphaned, 0, "\(table) kept rows belonging to the removed account")
            let survivors = try await rowCount(store, table: table, account: Account.migratedID)
            XCTAssertEqual(survivors, before[table], "\(table) lost rows belonging to the OTHER account")
        }
        let remaining = try await store.accounts().map(\.id)
        XCTAssertEqual(remaining, [Account.migratedID])
    }

    func testRemovingTheMigratedAccountLeavesTheSecondOneWhole() async throws {
        // The direction that matters: nothing may special-case `Account.migratedID`.
        let store = try await twoAccountStore()
        try await store.removeAccount(id: Account.migratedID)

        let remaining = try await store.accounts()
        XCTAssertEqual(remaining.map(\.id), ["second"])
        let secondState = try await store.syncState(accountId: "second")
        XCTAssertNotNil(secondState)
        let migrated = try await store.account(id: Account.migratedID)
        XCTAssertNil(migrated)
    }

    func testRemovingAnAccountThatIsNotThereIsNotAnError() async throws {
        let store = try await twoAccountStore()
        try await store.removeAccount(id: "never-existed")
        let remaining = try await store.accounts()
        XCTAssertEqual(remaining.count, 2)
    }

    // MARK: setAccountOrder

    func testOrderingAccountsSurvivesAReadBack() async throws {
        let store = try await twoAccountStore()
        let before = try await store.accounts()
        XCTAssertEqual(before.map(\.id), [Account.migratedID, "second"])

        try await store.setAccountOrder(["second", Account.migratedID])

        let after = try await store.accounts()
        XCTAssertEqual(after.map(\.id), ["second", Account.migratedID])
    }

    func testOrderingIgnoresIdsItDoesNotKnow() async throws {
        let store = try await twoAccountStore()
        try await store.setAccountOrder(["ghost", "second", Account.migratedID])
        let after = try await store.accounts()
        XCTAssertEqual(after.map(\.id), ["second", Account.migratedID])
    }

    // MARK: accountsMissingSyncState

    func testAnAccountThatHasNeverSyncedIsReportedAndAnEstablishedOneIsNot() async throws {
        let store = try MailStore()
        try await seed(store, account: Account.migratedID, sortIndex: 0)          // has a cursor
        try await store.upsertAccount(Account(id: "fresh", email: "fresh@x.com", sortIndex: 1))  // has none

        let missing = try await store.accountsMissingSyncState()

        XCTAssertEqual(missing, ["fresh"], "a newly added account must be the one that needs a full sync")
    }

    func testRemovingAnAccountRemovesItFromTheNeedsSyncAnswerRatherThanAddingIt() async throws {
        // The wedge, at store level: deleting an account cascades its sync_state row away, and anything
        // that then asks "is this account synced?" gets `nil` and tries to full-sync a row that is gone.
        let store = try await twoAccountStore()
        try await store.removeAccount(id: Account.migratedID)

        let missing = try await store.accountsMissingSyncState()

        XCTAssertEqual(missing, [], "a deleted account must stop being asked about, not start needing a sync")
    }

    func testEveryAccountIsMissingOnAFreshStore() async throws {
        let store = try MailStore()
        let missing = try await store.accountsMissingSyncState()
        XCTAssertEqual(missing, [Account.migratedID])
    }
}

extension AccountLifecycleTests {
    /// The live defect this closes: `allLabels` defaulted to the migrated account, five UI call sites
    /// called it bare, and the sidebar therefore listed ONE account's folders while its badges counted
    /// every account's mail.
    func testLabelsComeBackForTheAccountsAsked() async throws {
        let store = try await twoAccountStore()

        let first = try await store.allLabels(accounts: [Account.migratedID]).map(\.id).sorted()
        let second = try await store.allLabels(accounts: ["second"]).map(\.id).sorted()
        let both = try await store.allLabels(accounts: [Account.migratedID, "second"]).map(\.id).sorted()

        XCTAssertEqual(first, ["INBOX", "L-primary"])
        XCTAssertEqual(second, ["INBOX", "L-second"])
        XCTAssertEqual(both, ["INBOX", "INBOX", "L-primary", "L-second"],
                       "a unified scope shows both accounts' INBOX rows; they are different rows")
    }

    func testAnEmptyScopeReturnsNoLabelsRatherThanEveryLabel() async throws {
        // A query that quietly widens to everything when handed nothing is the failure mode this
        // whole slice exists to prevent.
        let store = try await twoAccountStore()
        let v1 = try await store.allLabels(accounts: []).count
        XCTAssertEqual(v1, 0)
    }
}
