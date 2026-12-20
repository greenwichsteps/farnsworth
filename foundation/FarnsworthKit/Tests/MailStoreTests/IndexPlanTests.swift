import XCTest
import GRDB
@testable import MailStore

/// Guards against a silent scaling cliff: `message.threadId` and `attachment.messageId` are foreign-key
/// child columns, and SQLite does NOT auto-index those. Without an index every `messages(inThread:)`,
/// every thread-summary list query (`WHERE threadId IN (...)`), and every per-message attachment lookup
/// full-scans its table — invisible on a small mailbox, O(n) per read at 200k (the GRE-182 concern).
///
/// EXPLAIN QUERY PLAN asserts the planner actually uses the index (schema-driven, so it holds on an empty
/// in-memory store — no need to seed 200k rows and time it, which would be flaky).
final class IndexPlanTests: XCTestCase {
    /// Human-readable query plan: the `detail` column of each EXPLAIN QUERY PLAN row, joined.
    private func plan(_ store: MailStore, _ sql: String, _ args: StatementArguments = []) async throws -> String {
        try await store.dbWriter.read { db in
            try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN \(sql)", arguments: args)
                .map { ($0["detail"] as String?) ?? "" }
                .joined(separator: " | ")
        }
    }

    // Assert on the SPECIFIC index name, not a generic "USING INDEX": a threadId query can pick up an
    // unrelated index (e.g. the message_label labelId index via a JOIN) and satisfy a generic check while
    // still full-scanning `message` on threadId. Naming the index guards exactly the access path claimed.
    /// GRE-381: the contact lookup by address (suggestions, avatars) must seek, not scan.
    func testContactByAddressUsesItsIndex() async throws {
        let store = try MailStore()
        let p = try await plan(store, "SELECT * FROM contact WHERE address = ?", ["a@x.com"])
        XCTAssertTrue(p.contains("contact_on_address"), "contact lookup must use the address index; plan: \(p)")
        XCTAssertFalse(p.contains("SCAN contact"), "contact lookup must not full-scan; plan: \(p)")
    }

    /// GRE-382: the statement `inviteSequences` runs, wrappers and join included, seeks the UID index.
    func testInviteSequencesUsesItsIndex() async throws {
        let store = try MailStore()
        let p = try await plan(store, MailStore.inviteSequencesSQL, ["a", "u1"])
        XCTAssertTrue(p.contains("message_body_on_calendarUID"), "invite lookup must use the UID index; plan: \(p)")
        XCTAssertFalse(p.contains("SCAN b") || p.contains("SCAN message_body"), "must not full-scan message_body; plan: \(p)")
    }

    func testMessagesByThreadUsesIndexNotFullScan() async throws {
        let store = try MailStore()
        // Exactly what messages(inThread:) issues.
        let p = try await plan(store, "SELECT * FROM message WHERE threadId = ? ORDER BY internalDate, id", ["t1"])
        XCTAssertTrue(p.contains("message_on_threadId"), "messages-by-thread must use the threadId index; plan: \(p)")
        XCTAssertFalse(p.contains("SCAN message"), "messages-by-thread must not full-scan message; plan: \(p)")
    }

    func testThreadSummaryListQueryUsesIndexNotFullScan() async throws {
        let store = try MailStore()
        // The outer shape of every thread-summary list query (threadSummaries(inLabel:) etc.):
        // an IN-list of threadIds selected against the message table.
        let p = try await plan(store, """
            SELECT * FROM message WHERE threadId IN (
                SELECT DISTINCT message.threadId FROM message
                JOIN message_label ON message_label.messageId = message.id
                WHERE message_label.labelId = ?)
            """, ["INBOX"])
        // The OUTER `threadId IN (...)` resolution against message must use the threadId index specifically,
        // not scan the whole message table (a generic USING-INDEX check here is satisfied by the JOIN's
        // labelId index even while the outer still scans — hence the named assertion).
        XCTAssertTrue(p.contains("message_on_threadId"), "list query must use the threadId index; plan: \(p)")
    }

    func testAttachmentsByMessageUsesIndexNotFullScan() async throws {
        let store = try MailStore()
        let p = try await plan(store, "SELECT * FROM attachment WHERE messageId = ?", ["m1"])
        XCTAssertTrue(p.contains("attachment_on_messageId"), "attachments-by-message must use the messageId index; plan: \(p)")
        XCTAssertFalse(p.contains("SCAN attachment"), "attachments-by-message must not full-scan attachment; plan: \(p)")
    }

    /// GRE-448. Unthreaded All Mail lists every message newest first, so without a date index SQLite
    /// sorts the whole table before returning a row. Both assertions matter: a single-column date index
    /// satisfies the first while still sorting every tie group ("USE TEMP B-TREE FOR LAST TERM OF ORDER
    /// BY", measured), which is why the index carries `id` as well.
    ///
    /// Planned on the statement that RUNS, account scope and limit included (store audit F1,
    /// 2026-10-14). This test used to plan the filter alone, and passed while production's bare
    /// `m.accountId IN (...)` started the page from `message_on_accountId`, read every message of the
    /// account and sorted them all: 1.0 s a page on 200k messages. The scope is `+m.accountId`.
    func testMessageSummariesAllMailOrdersThroughTheDateIndex() async throws {
        let store = try MailStore()
        for accounts: Set<String> in [["a"], ["a", "b"]] {
            let page = MailStore.messagePageSQL(where: MailStore.allMailMessageFilter, arguments: [],
                                                accounts: accounts, limit: 301)
            let p = try await plan(store, page.sql, page.arguments)
            XCTAssertTrue(p.hasPrefix("SCAN m USING INDEX message_on_internalDate"),
                          "All Mail must walk the date index; plan: \(p)")
            XCTAssertFalse(p.contains("TEMP B-TREE"), "All Mail must not sort in a temp B-tree; plan: \(p)")
            XCTAssertFalse(p.contains("message_on_accountId"),
                           "the account scope must not drive the page; plan: \(p)")
        }
    }

    /// GRE-578: the Spotlight backfill pages the whole store newest first. Each page must seek the date
    /// index from its cursor, never sort the store.
    func testTheSpotlightBackfillPageSeeksTheDateIndex() async throws {
        let store = try MailStore()
        for cursor in [nil, IndexCursor(date: Date(), id: "m")] {
            let page = MailStore.indexingPageSQL(olderThan: cursor, limit: 500)
            let p = try await plan(store, page.sql, page.arguments)
            XCTAssertTrue(p.contains("USING INDEX message_on_internalDate"), "plan: \(p)")
            XCTAssertFalse(p.contains("TEMP B-TREE"), "plan: \(p)")
        }
    }

    /// The same scope on the other Messages-mode pages: a label mailbox and the split Inbox select from
    /// their label rows, and the account scope must not take over and walk every message of the account
    /// instead. On an empty schema these already started from the label rows with the bare scope too
    /// (checked by mutation, 2026-10-14), so this guards the shape against a future change of the
    /// filter rather than pinning the `+`; the All Mail test above pins that.
    func testAMessagesModeLabelPageIsNotDrivenByTheAccountScope() async throws {
        let store = try MailStore()
        let accounts: Set<String> = ["a", "b"]
        let label = MailStore.labelMessageFilter("IMPORTANT")
        let inbox = MailStore.inboxMessageFilter(InboxSplit(splitOut: ["b": [.social, .promotions]]), accounts: accounts)
        for (name, filter) in [("label", label), ("split inbox", inbox)] {
            let page = MailStore.messagePageSQL(where: filter.sql, arguments: StatementArguments(filter.arguments),
                                                accounts: accounts, limit: 301)
            let p = try await plan(store, page.sql, page.arguments)
            XCTAssertFalse(p.contains("message_on_accountId"),
                           "\(name): the account scope must not drive the page; plan: \(p)")
        }
    }

    /// A page's labels are read by its own (account, id) pairs: one primary-key probe per row, never a
    /// walk of the account's label rows (store audit F1: that walk was 0.9 s of All Mail's 1.4 s).
    func testAPagesLabelsAreReadByTheirPairs() async throws {
        let p = try await plan(try MailStore(), MailStore.labelsOfPairsSQL, ["[]"])
        XCTAssertTrue(p.contains("SEARCH ml USING COVERING INDEX sqlite_autoindex_message_label_1 (accountId=? AND messageId=?)"),
                      "labels must be probed by the pair; plan: \(p)")
        XCTAssertFalse(p.contains("SCAN ml"), "labels must not scan message_label; plan: \(p)")
        XCTAssertFalse(p.contains("message_label_on_labelId"), "labels must not walk the label index; plan: \(p)")
    }

    /// GRE-515. The conversation header's chips, read twice every time a conversation opens. With no
    /// `sqlite_stat1` the planner preferred to drive the join from `message_label_on_labelId`, which
    /// hands back `DISTINCT labelId` already sorted but walks every label row the ACCOUNT has before
    /// the thread filter applies: 140 ms median and 712 ms cold on the founder's 134k messages, against
    /// 0.7 ms thread first. Both names are asserted: the first says where the join starts, the second
    /// that the account-wide index is not in the plan at all.
    func testTheConversationChipQueryStartsFromTheThreadNotTheLabels() async throws {
        let store = try MailStore()
        let p = try await plan(store, MailStore.threadLabelIDsSQL, ["t1", Account.migratedID])
        XCTAssertTrue(p.hasPrefix("SEARCH m USING INDEX message_on_account_threadId"),
                      "the chip query must start from the thread's own messages; plan: \(p)")
        XCTAssertFalse(p.contains("message_label_on_labelId"),
                       "the chip query must not walk the account's label index; plan: \(p)")
    }

    /// GRE-529. All Mail's page is chosen by walking messages newest first and stopping early, which is
    /// only cheap if the walk RUNS ON the date index: a plan that sorts in a temp B-tree reads the whole
    /// mailbox before returning its first row, and one that starts from the account index does too.
    func testTheAllMailWalkRunsOnTheDateIndex() async throws {
        let store = try MailStore()
        let scope = MailStore.accountScope(["a", "b"], column: "+m.accountId")
        let p = try await plan(store, MailStore.allMailWalkSQL(scope: scope.clause), StatementArguments(scope.arguments))
        XCTAssertTrue(p.hasPrefix("SEARCH m USING INDEX message_on_internalDate"),
                      "the walk must run on the date index; plan: \(p)")
        XCTAssertFalse(p.contains("TEMP B-TREE"), "the walk must not sort; plan: \(p)")
    }

    /// All Mail, founder 2026-09-29: the Inbox took 213 ms to list 20 conversations. The account scope
    /// wrapped around every mailbox's selection was pushed down into it, and `accountId IN (...)` then
    /// started the selection from `message_on_account_threadId` on the account alone, walking all 134k
    /// of the founder's messages with three label probes each. `scopedSelection` spells it
    /// `+accountId`, which keeps the meaning and denies the index. Planned on the statement that runs,
    /// for the Inbox split and unsplit and a plain label, with two accounts in scope as the founder has.
    func testTheAccountScopeDoesNotStartALabelMailboxFromEveryMessageOfTheAccount() async throws {
        let store = try MailStore()
        let accounts: Set<String> = ["a", "b"]
        let split = InboxSplit(splitOut: ["b": [.social, .promotions, .updates, .forums]])
        let selections: [(String, (sql: String, arguments: [String]))] = [
            ("inbox, split", MailStore.inboxThreadIDsSQL(split, accounts: accounts)),
            ("inbox, unsplit", MailStore.inboxThreadIDsSQL(.unsplit, accounts: accounts)),
            ("sent", MailStore.labelThreadIDsSQL("SENT")),
        ]
        for (name, selection) in selections {
            let scoped = MailStore.scopedSelection(selection.sql, arguments: StatementArguments(selection.arguments),
                                                   accounts: accounts)
            let p = try await plan(store, scoped.sql, scoped.arguments)
            XCTAssertFalse(p.contains("message_on_account_threadId (accountId=?)"),
                           "\(name) must not walk the account's messages to find its label rows; plan: \(p)")
        }
    }
}

/// Guards the class of defect that a correctness suite cannot see at all (GRE-182).
///
/// `unreadThreadCounts` — the query drawing the sidebar's unread badges on every sync — measured
/// **1,091 seconds** on 200,000 messages. Eighteen minutes, with every test green, because the result
/// was CORRECT. It had become correct at a catastrophic price when GRE-452 reshaped it, and nothing
/// could see that: the founder's own mailbox holds about 300 threads, where the same work is
/// imperceptible.
///
/// The cause has a name and SQLite prints it. A subquery that references a column of the OUTER query
/// cannot be materialised, so the planner re-runs it once per outer row, and `EXPLAIN QUERY PLAN`
/// says `CORRELATED LIST SUBQUERY` in as many words. That makes this guard deterministic, instant and
/// machine-independent — unlike a wall-clock threshold, which fails on a slow machine rather than on
/// a regression and teaches people to ignore it.
///
/// **LIST specifically, not every `CORRELATED`.** A correlated SCALAR subquery is the ordinary shape
/// of `NOT EXISTS (SELECT 1 ... WHERE t.messageId = m.id ...)`, which these queries use to exclude
/// trashed messages and which SQLite resolves as an indexed point lookup per row: correlated, cheap,
/// and not worth forbidding. A correlated LIST subquery is an `IN (...)` SET rebuilt from scratch for
/// every outer row, and that is the one that cost eighteen minutes. The first version of this guard
/// banned both and failed immediately on the CORRECT query, which is how the distinction was found.
///
/// It runs on an EMPTY store on purpose. The plan comes from the schema, not from the data.
final class QueryPlanCorrelationTests: XCTestCase {
    private func plan(_ store: MailStore, _ sql: String, _ args: StatementArguments = []) async throws -> String {
        try await store.dbWriter.read { db in
            try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN \(sql)", arguments: args)
                .map { ($0["detail"] as String?) ?? "" }
                .joined(separator: " | ")
        }
    }

    /// Reads `MailStore.unreadThreadCountsSQL`, the string the store actually executes — not a copy.
    func testTheUnreadBadgeQueryHasNoCorrelatedSubquery() async throws {
        let (sql, args) = MailStore.unreadThreadCountsSQL(accounts: [Account.migratedID])
        let p = try await plan(try MailStore(), sql, StatementArguments(args))
        XCTAssertFalse(p.contains("CORRELATED LIST SUBQUERY"),
                       "the unread badge query rebuilds an IN-set per row again, which cost 1,091s "
                           + "on 200k messages the last time; plan: \(p)")
    }

    /// Store audit F2 (2026-10-15): the badge query counts OUTWARD from the unread threads. It seeks the
    /// `UNREAD` label rows, then each unread thread's messages by pair, then their labels by key. The
    /// shape it replaced walked every label row of the account (`message_label_on_labelId
    /// (accountId=?)`, 0.96 s at 200k), and the planner left alone picks the covering primary key on
    /// `accountId` alone, which is the same walk. Checked with one account and with two, since an
    /// `IN` list of two can plan differently from one.
    func testTheUnreadBadgeQueryStartsFromTheUnreadRows() async throws {
        for accounts: Set<String> in [[Account.migratedID], [Account.migratedID, "second"]] {
            let (sql, args) = MailStore.unreadThreadCountsSQL(accounts: accounts)
            let p = try await plan(try MailStore(), sql, StatementArguments(args))
            XCTAssertTrue(p.contains("SEARCH u USING INDEX message_label_on_labelId (accountId=? AND labelId=?)"),
                          "the unread sets no longer seek the UNREAD label rows; plan: \(p)")
            XCTAssertTrue(p.contains("SEARCH m USING INDEX message_on_account_threadId (accountId=? AND threadId=?)"),
                          "the unread threads' messages are no longer looked up by pair; plan: \(p)")
            XCTAssertTrue(p.contains("SEARCH ml USING COVERING INDEX sqlite_autoindex_message_label_1 (accountId=? AND messageId=?)"),
                          "the labels are no longer read per message by key; plan: \(p)")
            for walk in ["message_label_on_labelId (accountId=?)", "sqlite_autoindex_message_label_1 (accountId=?)",
                         "message_on_account_threadId (accountId=?)"] {
                XCTAssertFalse(p.contains(walk), "the badge query walks the whole account again (\(walk)); plan: \(p)")
            }
            // Line by line, so a scan is caught wherever it sits in the plan, the last line included,
            // and `SCAN u` does not match the legitimate `SCAN unread_live`.
            let lines = p.components(separatedBy: " | ")
            for alias in ["m", "m2", "ml", "u", "t", "t2"] {
                XCTAssertFalse(lines.contains { $0 == "SCAN \(alias)" || $0.hasPrefix("SCAN \(alias) ") },
                               "the badge query scans \(alias); plan: \(p)")
            }
        }
    }

    /// The guard has to be able to FAIL, or it guards nothing. This is the shape the query had before
    /// the fix, reduced to its essence: the `ml.labelId` reference inside the IN-set is the whole bug.
    func testTheGuardActuallyDetectsCorrelation() async throws {
        let correlated = """
            SELECT ml.labelId, COUNT(DISTINCT m.threadId) FROM message m
            JOIN message_label ml ON ml.messageId = m.id
            WHERE m.threadId IN (
                SELECT m2.threadId FROM message m2
                WHERE ml.labelId = 'TRASH' OR m2.id IS NOT NULL)
            GROUP BY ml.labelId
            """
        let p = try await plan(try MailStore(), correlated)
        XCTAssertTrue(p.contains("CORRELATED LIST SUBQUERY"),
                      "SQLite no longer reports a correlated list subquery in its plan, so the guard "
                          + "above is vacuous and needs a new mechanism; plan: \(p)")
    }

    /// The other list queries, in the shape `summariesViaSQL` assembles them. Not read from source the
    /// way the badge query is, because these are built by interpolating a caller's selection — so this
    /// is a copy, and it is a copy of the SHAPE rather than of a literal, which is what makes it worth
    /// having: the thing being asserted is that a thread-id set is never tied to its outer row.
    func testTheThreadSummaryAggregatesAreNotCorrelated() async throws {
        let store = try MailStore()
        let selection = """
            SELECT DISTINCT message.threadId FROM message
            JOIN message_label ON message_label.messageId = message.id
            WHERE message_label.labelId = ?
            """
        for sql in [
            "SELECT DISTINCT threadId, COUNT(*) OVER (PARTITION BY threadId) FROM message "
                + "WHERE threadId IN (\(selection))",
            "SELECT m.threadId, ml.labelId, COUNT(*) FROM message m "
                + "JOIN message_label ml ON ml.messageId = m.id "
                + "WHERE ml.labelId IN ('UNREAD', 'DRAFT') AND m.threadId IN (\(selection)) "
                + "GROUP BY m.threadId, ml.labelId",
        ] {
            let p = try await plan(store, sql, ["INBOX"])
            XCTAssertFalse(p.contains("CORRELATED LIST SUBQUERY"), "plan: \(p)\nfor: \(sql)")
        }
    }
}
