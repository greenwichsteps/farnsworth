import XCTest
@testable import MailStore

/// GRE-205: every list query takes a set of accounts, and a unified scope is just "all of them".
///
/// **Both accounts here use the SAME thread and message ids on purpose.** Composite keys make that
/// legal, Gmail ids are time-derived rather than random so it is reachable in the wild, and it is the
/// one case where scoping only the thread-id selection is not enough: the aggregate that DESCRIBES a
/// thread must be scoped too, or one row is summarised from two accounts' messages.
final class ScopedListTests: XCTestCase {
    private let both: Set<String> = [Account.migratedID, "second"]

    /// Bypasses `MailStore.upsertMessageLabels` / `MailStore.link` entirely and writes the join row
    /// directly. `link` now takes the account straight from the `MessageLabel` it is given and scopes
    /// its SELECT to `id = ? AND accountId = ?` (GRE-205 Task 2; no longer the old
    /// `ORDER BY accountId LIMIT 1` guess this comment used to describe), so it plants a label under
    /// either account of a colliding fixture correctly. This helper still goes straight to SQL so this
    /// LIST-scoping fixture does not depend on the label-write path's own behaviour, which has its own
    /// coverage in `AccountTests.testALabelAssociationTakesItsAccountFromTheRow`.
    private func linkDirect(_ s: MailStore, messageId: String, labelId: String, accountId: String) async throws {
        try await s.dbWriter.write { db in
            try db.execute(sql: """
                INSERT INTO message_label (messageId, labelId, accountId) VALUES (?, ?, ?)
                ON CONFLICT DO NOTHING
                """, arguments: [messageId, labelId, accountId])
        }
    }

    private func store() async throws -> MailStore {
        let s = try MailStore()
        for id in [Account.migratedID, "second"] {
            try await s.upsertAccount(Account(id: id, email: "\(id)@x.com", sortIndex: id == "second" ? 1 : 0))
            try await s.upsertLabels([Label(id: "INBOX", name: "Inbox", type: "system", accountId: id)])
            try await s.upsertThreads([Thread(id: "shared-thread", accountId: id)])
            try await s.upsertMessages([
                Message(id: "shared-message", threadId: "shared-thread",
                        sender: "\(id)@x.com", subject: "from \(id)", snippet: "s",
                        internalDate: Date(timeIntervalSince1970: id == "second" ? 2_000 : 1_000),
                        accountId: id),
            ])
            try await linkDirect(s, messageId: "shared-message", labelId: "INBOX", accountId: id)
        }
        return s
    }

    func testAThreadListScopedToOneAccountShowsOnlyThatAccountsMail() async throws {
        let s = try await store()
        let first = try await s.threadSummaries(inLabel: "INBOX", accounts: [Account.migratedID])
        XCTAssertEqual(first.count, 1)
        XCTAssertEqual(first.first?.subject, "from primary")

        let second = try await s.threadSummaries(inLabel: "INBOX", accounts: ["second"])
        XCTAssertEqual(second.first?.subject, "from second")
    }

    /// The collision case. Scoping only the thread-id SELECT leaves this passing while the summary
    /// silently aggregates both accounts' messages into one row.
    func testAThreadScopedToOneAccountIsNotDescribedUsingTheOtherAccountsMessages() async throws {
        let s = try await store()
        let first = try await s.threadSummaries(inLabel: "INBOX", accounts: [Account.migratedID])
        XCTAssertEqual(first.first?.messageCount, 1,
                       "the summary counted the other account's message in this account's thread")
    }

    func testAUnifiedScopeShowsBothAccounts() async throws {
        let s = try await store()
        let all = try await s.threadSummaries(inLabel: "INBOX", accounts: both)
        XCTAssertEqual(all.count, 2, "two accounts each holding a thread with this id is two rows")
    }

    func testAnEmptyScopeShowsNothing() async throws {
        let s = try await store()
        let v1 = try await s.threadSummaries(inLabel: "INBOX", accounts: []).count
        XCTAssertEqual(v1, 0)
        let v2 = try await s.messageSummaries(inLabel: "INBOX", accounts: []).count
        XCTAssertEqual(v2, 0)
        let v3 = try await s.threadSummariesAllMail(accounts: []).count
        XCTAssertEqual(v3, 0)
    }

    func testMessageListsScopeTheSameWay() async throws {
        let s = try await store()
        let v1 = try await s.messageSummaries(inLabel: "INBOX", accounts: ["second"]).count
        XCTAssertEqual(v1, 1)
        let v2 = try await s.messageSummaries(inLabel: "INBOX", accounts: both).count
        XCTAssertEqual(v2, 2)
        let v3 = try await s.messageSummariesAllMail(accounts: both).count
        XCTAssertEqual(v3, 2)
    }

    /// The badge half of the inconsistency: these ran unscoped while `allLabels` was pinned to one
    /// account, so a second account's mail was counted in badges whose label list could not show it.
    func testUnreadCountsFollowTheScope() async throws {
        let s = try await store()
        try await s.upsertLabels([Label(id: "UNREAD", name: "Unread", type: "system"),
                                  Label(id: "UNREAD", name: "Unread", type: "system", accountId: "second")])
        try await linkDirect(s, messageId: "shared-message", labelId: "UNREAD", accountId: "second")

        let v1 = try await s.unreadThreadCounts(accounts: [Account.migratedID])["INBOX"] ?? 0
        XCTAssertEqual(v1, 0)
        let v2 = try await s.unreadThreadCounts(accounts: ["second"])["INBOX"]
        XCTAssertEqual(v2, 1)
        let v3 = try await s.unreadMessageCounts(accounts: ["second"])["INBOX"]
        XCTAssertEqual(v3, 1)
    }

    /// **Fix round 1 (review Important).** The CTEs used to key on bare `threadId`, so an unread
    /// message on ONE account's copy of a colliding thread id marked the OTHER account's differently
    /// owned same-named thread unread too, whenever BOTH accounts were in scope at once, which is
    /// the unified case and the DEFAULT. `testUnreadCountsFollowTheScope` above cannot see this: it
    /// only ever scopes ONE account at a time, and a single-account scope has no other account inside
    /// it to leak from, exactly as a migrated-account-only fixture cannot see a scoping bug at all
    /// (this plan's own global constraint, one level up).
    ///
    /// `COUNT(DISTINCT m.threadId)` hides the leak for a label BOTH accounts' copies share (INBOX,
    /// used above): the wrongly-marked row and the genuinely-marked one carry the identical STRING,
    /// so the count collapses to the same total either way, bug or no bug. STARRED here is added ONLY
    /// to the migrated account's copy, so the leak is visible on its own: a correct implementation
    /// must never mark it, and the bug marks it anyway.
    func testAnUnreadMessageInOneAccountDoesNotMarkAnotherAccountsSameNamedThreadUnread() async throws {
        let s = try await store()
        try await s.upsertLabels([Label(id: "UNREAD", name: "Unread", type: "system"),
                                  Label(id: "UNREAD", name: "Unread", type: "system", accountId: "second"),
                                  Label(id: "STARRED", name: "Starred", type: "system")])
        try await linkDirect(s, messageId: "shared-message", labelId: "STARRED", accountId: Account.migratedID)
        try await linkDirect(s, messageId: "shared-message", labelId: "UNREAD", accountId: "second")

        let counts = try await s.unreadThreadCounts(accounts: both)
        XCTAssertNil(counts["STARRED"],
                     "the migrated account's thread was marked unread by the OTHER account's unread message on a same-named thread")
    }
}
