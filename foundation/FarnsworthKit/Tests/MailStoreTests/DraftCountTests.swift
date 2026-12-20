import XCTest
@testable import MailStore
import GRDB

/// The sidebar's Drafts number (GRE-537): every draft, not unread ones, per account, summed under All
/// Accounts, and a TRASHED draft does not count (Gmail keeps both labels on one).
final class DraftCountTests: XCTestCase {
    private let a = Account.migratedID, b = "second"

    private func store() async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertAccount(Account(id: a, email: "a@example.com", sortIndex: 0))
        try await s.upsertAccount(Account(id: b, email: "b@example.com", sortIndex: 1))
        for acct in [a, b] {
            try await s.upsertLabels(["DRAFT", "TRASH", "UNREAD", "INBOX"].map {
                Label(id: $0, name: $0, type: "system", accountId: acct) })
            try await s.upsertThreads([Thread(id: "T", accountId: acct)])
        }
        // a: two drafts (one read, one oddly unread), one trashed draft, one ordinary inbox message.
        // b: one draft, and a message with the SAME id as a's first draft that is NOT a draft.
        let msgs: [(String, String, [String])] = [
            (a, "d1", ["DRAFT"]), (a, "d2", ["DRAFT", "UNREAD"]), (a, "d3", ["DRAFT", "TRASH"]), (a, "m1", ["INBOX"]),
            (b, "e1", ["DRAFT"]), (b, "d1", ["INBOX"]),
        ]
        for (acct, id, labels) in msgs {
            try await s.upsertMessages([Message(id: id, threadId: "T", subject: "S",
                                                internalDate: Date(timeIntervalSince1970: 1), accountId: acct)])
            try await s.upsertMessageLabels(labels.map { MessageLabel(messageId: id, labelId: $0, accountId: acct) })
        }
        return s
    }

    func testEachAccountCountsItsOwnDraftsAndNotTrashedOnes() async throws {
        let s = try await store()
        let first = try await s.draftCount(accounts: [a])
        let second = try await s.draftCount(accounts: [b])
        let both = try await s.draftCount(accounts: [a, b])
        XCTAssertEqual(first, 2, "d1 and d2; d3 is in the trash")
        XCTAssertEqual(second, 1, "e1 only; b's d1 shares an id with a draft in a but is not one")
        XCTAssertEqual(both, 3)
        let none = try await s.draftCount(accounts: [])
        XCTAssertEqual(none, 0)
    }

    /// A schema fact, so planned on an empty store: the count reads the (accountId, labelId) index and
    /// the primary key, never a scan of message_label.
    func testTheCountUsesTheIndexNotAScan() async throws {
        let s = try MailStore()
        let (sql, args) = MailStore.draftCountSQL(accounts: [a, b])
        let plan = try await s.dbWriter.read { db in
            try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN " + sql, arguments: StatementArguments(args))
                .map { $0["detail"] as String }.joined(separator: " | ")
        }
        XCTAssertTrue(plan.contains("message_label_on_labelId"), plan)
        XCTAssertFalse(plan.contains("SCAN ml"), plan)
        XCTAssertFalse(plan.contains("SCAN message_label"), plan)
    }
}
