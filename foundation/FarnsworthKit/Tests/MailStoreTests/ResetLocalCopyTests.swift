import XCTest
import GRDB
@testable import MailStore

/// Reset Local Copy (founder, 2026-09-29): one account's cached mail goes, the account stays, and the
/// next sync downloads it again. Two accounts throughout: the other one must not lose a single row.
final class ResetLocalCopyTests: XCTestCase {
    private let a = Account.migratedID
    private let b = "second"

    private func seed(_ s: MailStore, _ id: String, sortIndex: Int) async throws {
        try await s.upsertAccount(Account(id: id, email: "\(id)@example.com", sortIndex: sortIndex))
        try await s.saveAccountSetup(id: id, nickname: "Nick \(id)", categorizedInbox: true,
                                     splitCategories: [.social], completedAt: Date(timeIntervalSince1970: 5))
        try await s.upsertLabels([Label(id: "INBOX", name: "Inbox", type: "system", accountId: id),
                                  Label(id: "L-\(id)", name: "Mercury", type: "user", accountId: id)])
        try await s.upsertThreads([Thread(id: "t-\(id)", accountId: id)])
        try await s.upsertMessages([Message(id: "m-\(id)", threadId: "t-\(id)", sender: "a@x.com",
                                            subject: "zeppelin \(id)", internalDate: Date(timeIntervalSince1970: 1_000),
                                            accountId: id)])
        try await s.upsertMessageLabels([MessageLabel(messageId: "m-\(id)", labelId: "INBOX", accountId: id)])
        try await s.setBody(MessageBody(messageId: "m-\(id)", plain: "body", accountId: id), messageID: "m-\(id)")
        try await s.upsertAttachment(Attachment(id: "att-\(id)", messageId: "m-\(id)", accountId: id))
        try await s.upsertInlineImage(InlineImage(messageId: "m-\(id)", contentId: "cid-\(id)",
                                                  mimeType: "image/png", filePath: "/tmp/\(id).png", accountId: id))
        try await s.upsertDraft(Draft(id: "d-\(id)", messageId: "m-\(id)", accountId: id))
        try await s.setSyncState(SyncState(historyId: "100", accountId: id))
        try await s.makeContactsUsable(id)
        // GRE-381: contacts are not mail. A reset keeps them (and their sync tokens).
        try await s.applyContacts(accountId: id, source: "contacts",
                                  people: [ContactPerson(resourceName: "people/\(id)", name: "C",
                                                         emails: ["c-\(id)@x.com"], photoURL: nil, deleted: false)],
                                  full: true, syncToken: "tok", at: Date(timeIntervalSince1970: 1_000))
    }

    /// Every table with an `accountId` column, found from the schema, so a table added later is
    /// counted without anyone remembering to list it here.
    private func rowCounts(_ s: MailStore, account: String) async throws -> [String: Int] {
        try await s.dbWriter.read { db in
            let tables = try String.fetchAll(db, sql: """
                SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%'
                  AND name NOT LIKE 'message_ft%'
                """)
            var counts: [String: Int] = [:]
            for table in tables {
                let columns = try Row.fetchAll(db, sql: "PRAGMA table_info(\(table))").map { $0["name"] as String }
                let column = table == "account" ? "id" : "accountId"
                guard columns.contains(column) else { continue }
                counts[table] = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM \(table) WHERE \(column) = ?",
                                                 arguments: [account]) ?? 0
            }
            return counts
        }
    }

    func testTheAccountsMailGoesAndTheAccountAndTheOtherAccountStay() async throws {
        let s = try MailStore()
        try await seed(s, a, sortIndex: 0)
        try await seed(s, b, sortIndex: 1)
        let bBefore = try await rowCounts(s, account: b)
        // The sweep proves nothing about a table the fixture left empty (0 before, 0 after). The queue
        // tables are empty on purpose: a reset refuses over them (tested below).
        let aBefore = try await rowCounts(s, account: a)
        XCTAssertEqual(aBefore.filter { $0.value == 0 }.keys.sorted(), ["pending_mutation", "send_outbox"],
                       "a table the fixture does not seed, so this test cannot see it")

        try await s.resetLocalCopy(accountId: a)

        let aAfter = try await rowCounts(s, account: a)
        let notMail: Set<String> = ["account", "contact", "contact_sync"]
        XCTAssertEqual(aAfter.filter { !notMail.contains($0.key) && $0.value != 0 }, [:],
                       "tables still holding the reset account's rows")
        XCTAssertEqual(aAfter["contact"], aBefore["contact"], "a reset keeps the contacts")
        XCTAssertEqual(aAfter["contact_sync"], aBefore["contact_sync"], "a reset keeps the sync tokens")
        XCTAssertEqual(aAfter["account"], 1, "the account itself was removed")
        let bAfter = try await rowCounts(s, account: b)
        XCTAssertEqual(bAfter, bBefore, "the other account lost rows")

        let kept = try await s.account(id: a)
        XCTAssertEqual(kept?.nickname, "Nick \(a)")
        XCTAssertEqual(kept?.categorizedInbox, true)
        XCTAssertNotNil(kept?.setupCompletedAt, "the Account Added sheet would show again")
    }

    /// What brings the mail back: the next delta runs Phase 1 for an account with no cursor.
    func testTheNextSyncDownloadsItAgain() async throws {
        let s = try MailStore()
        try await seed(s, a, sortIndex: 0)
        try await seed(s, b, sortIndex: 1)

        try await s.resetLocalCopy(accountId: a)

        let missing = try await s.accountsMissingSyncState()
        XCTAssertEqual(missing, [a])
    }

    func testSearchNoLongerFindsTheResetAccountsMail() async throws {
        let s = try MailStore()
        try await seed(s, a, sortIndex: 0)
        try await seed(s, b, sortIndex: 1)

        try await s.resetLocalCopy(accountId: a)

        let hits = try await s.searchLocal("zeppelin", accounts: [a, b])
        XCTAssertEqual(hits.map(\.accountId), [b])
    }

    /// Changes made here that Gmail does not have yet would be deleted with the cache.
    func testQueuedChangesOrSendsRefuseTheResetAndNothingIsDeleted() async throws {
        let s = try MailStore()
        try await seed(s, a, sortIndex: 0)
        try await seed(s, b, sortIndex: 1)
        try await s.enqueueMutation(PendingMutation(id: "pm", messageId: "m-\(a)", addLabelIDs: ["STARRED"],
                                                    removeLabelIDs: [], createdAt: Date(), accountId: a))
        try await s.insertOutbox(OutboxEntry(id: "ob", draftId: nil, threadId: nil, toSummary: "x", subject: "S",
                                             status: "queued", attempts: 0, lastError: nil,
                                             createdAt: Date(), accountId: a))
        let before = try await rowCounts(s, account: a)

        do {
            try await s.resetLocalCopy(accountId: a)
            XCTFail("a reset went ahead over unsent changes")
        } catch let refusal as MailStore.LocalCopyHasUnsentChanges {
            XCTAssertEqual(refusal.count, 2)
        }

        let after = try await rowCounts(s, account: a)
        XCTAssertEqual(after, before, "a refused reset deleted something")
    }

    /// A failed send is not on its way: the refusal must be able to say so (review, 2026-09-30).
    func testFailedSendsAreCountedApart() async throws {
        let s = try MailStore()
        try await seed(s, a, sortIndex: 0)
        try await s.insertOutbox(OutboxEntry(id: "ob", draftId: nil, threadId: nil, toSummary: "x", subject: "S",
                                             status: "failed", attempts: 9, lastError: "bad recipient",
                                             createdAt: Date(), accountId: a))
        do {
            try await s.resetLocalCopy(accountId: a)
            XCTFail("a reset went ahead over a failed send")
        } catch let refusal as MailStore.LocalCopyHasUnsentChanges {
            XCTAssertEqual(refusal, MailStore.LocalCopyHasUnsentChanges(count: 1, failedSends: 1))
        }
    }

    /// Each half of the queue refuses on its own, and ANOTHER account's queue refuses nothing.
    func testOnlyThisAccountsQueueCounts() async throws {
        let s = try MailStore()
        try await seed(s, a, sortIndex: 0)
        try await seed(s, b, sortIndex: 1)
        try await s.insertOutbox(OutboxEntry(id: "ob", draftId: nil, threadId: nil, toSummary: "x", subject: "S",
                                             status: "queued", attempts: 0, lastError: nil,
                                             createdAt: Date(), accountId: b))
        try await s.enqueueMutation(PendingMutation(id: "pm", messageId: "m-\(b)", addLabelIDs: ["STARRED"],
                                                    removeLabelIDs: [], createdAt: Date(), accountId: b))

        try await s.resetLocalCopy(accountId: a)
        do {
            try await s.resetLocalCopy(accountId: b)
            XCTFail("the second account's queued send was ignored")
        } catch is MailStore.LocalCopyHasUnsentChanges {}
    }
}
