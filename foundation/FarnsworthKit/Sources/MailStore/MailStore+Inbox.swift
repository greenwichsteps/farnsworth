import Foundation
import GRDB

/// The Inbox under per-account Categorized Inbox rules (GRE-384).
///
/// Each list read here is the label mailbox's own statement (`labelThreadIDsSQL`,
/// `labelMessageFilter`) with ONE clause appended, built by `inboxCategoryExclusion`. When no account
/// in scope is split that clause is the empty string, so the SQL and its bound arguments are exactly
/// today's, label parameter included: `CategorizedInboxQueryTests.testAnUnsplitInboxIssuesTheLabelMailboxSQL`
/// pins the statement and `testAnUnsplitInboxIsExactlyTheInboxLabel` the rows and badges. The rule is
/// applied in the query, per message, never by filtering rows afterwards.
extension MailStore {
    /// The current split, read from the account rows. One owner: nothing caches this.
    public func inboxSplit() async throws -> InboxSplit {
        InboxSplit(accounts: try await accounts())
    }

    /// `AND NOT EXISTS (...)`: the message carries a category label that ITS OWN account splits out.
    ///
    /// One `OR` group per split account in scope, accounts sorted and tabs in Gmail's order so the SQL
    /// and its arguments are stable. `cat.accountId = <account>` is load-bearing: without it, account
    /// A's Social label on a message would hide account B's message sharing that bare id (composite
    /// keys allow the collision; `testTheExclusionMatchesTheAccountAndNotOnlyTheMessageID`). The probe
    /// is on `message_label`'s primary key `(accountId, messageId, labelId)`, both leading columns
    /// constrained; its cost is measured in `PerfBudgetTests` and `LargeMailboxPerfTests`, not assumed.
    ///
    /// `messageID` and `accountID` are the SQL expressions naming the candidate message's columns,
    /// which differ between the threaded (`message.`), unthreaded (`m.`) and badge (`ml.`) queries.
    static func inboxCategoryExclusion(_ split: InboxSplit, accounts: Set<String>,
                                       messageID: String, accountID: String) -> (clause: String, arguments: [String]) {
        var groups: [String] = []
        var arguments: [String] = []
        for account in accounts.sorted() {
            guard let hidden = split.splitOut[account] else { continue }
            let labels = MailCategory.splittable.filter(hidden.contains).map(\.labelID)
            let marks = labels.map { _ in "?" }.joined(separator: ", ")
            groups.append("(cat.accountId = ? AND cat.labelId IN (\(marks)))")
            arguments.append(account)
            arguments.append(contentsOf: labels)
        }
        guard !groups.isEmpty else { return ("", []) }
        let clause = """
            \n  AND NOT EXISTS (SELECT 1 FROM message_label cat
                              WHERE cat.messageId = \(messageID) AND cat.accountId = \(accountID)
                                AND (\(groups.joined(separator: " OR "))))
            """
        return (clause, arguments)
    }

    /// The thread-id selection behind `threadSummariesInInbox`: `labelThreadIDsSQL("INBOX")` plus the
    /// split clause. Exposed so a test can compare it, unsplit, with the label mailbox's statement.
    static func inboxThreadIDsSQL(_ split: InboxSplit, accounts: Set<String>) -> (sql: String, arguments: [String]) {
        let label = labelThreadIDsSQL("INBOX")
        let exclusion = inboxCategoryExclusion(split, accounts: accounts,
                                               messageID: "message.id", accountID: "message.accountId")
        return (label.sql + exclusion.clause, label.arguments + exclusion.arguments)
    }

    /// The row filter behind `messageSummariesInInbox`: `labelMessageFilter("INBOX")` plus the clause.
    static func inboxMessageFilter(_ split: InboxSplit, accounts: Set<String>,
                                   correlated: Bool = false) -> (sql: String, arguments: [String]) {
        let label = labelMessageFilter("INBOX", correlated: correlated)
        let exclusion = inboxCategoryExclusion(split, accounts: accounts, messageID: "m.id", accountID: "m.accountId")
        return (label.sql + exclusion.clause, label.arguments + exclusion.arguments)
    }

    /// Which of these conversations the Inbox lists right now, by the Inbox query's own rule (GRE-528).
    ///
    /// For a selected row carried past the loaded page (`MailListModel.carried`), which is re-read by
    /// ref, not by the Inbox query. Judged from the row's labels, a conversation recategorised into a
    /// tab its account splits out stayed in the Inbox while selected: the labels cannot see the split,
    /// and they are the thread's UNION while the query's rule is per message. This runs the very
    /// selection `threadSummariesInInbox` does, narrowed to `refs`, so the two cannot disagree.
    /// `refs` are `(accountId, threadId)` pairs.
    public func inboxHolds(threads refs: [MessageRef], accounts: Set<String>) async throws -> Set<MessageRef> {
        guard !refs.isEmpty else { return [] }
        let selection = Self.inboxThreadIDsSQL(try await inboxSplit(), accounts: accounts)
        let scope = Self.accountScope(accounts, column: "accountId")
        let pairs = try Self.pairsJSON(refs)
        return try await dbWriter.read { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT DISTINCT accountId, threadId FROM (\(selection.sql))
                WHERE \(scope.clause)
                  AND (accountId, threadId) IN (SELECT json_extract(value, '$[0]'), json_extract(value, '$[1]')
                                                FROM json_each(?))
                """, arguments: StatementArguments(selection.arguments) + StatementArguments(scope.arguments)
                    + [pairs])
            return Set(rows.map { MessageRef(accountId: $0["accountId"], id: $0["threadId"]) })
        }
    }

    /// The same question for message rows (threading off): `messageSummariesInInbox`'s own filter,
    /// narrowed to `refs`, which are `(accountId, messageId)` pairs.
    public func inboxHolds(messages refs: [MessageRef], accounts: Set<String>) async throws -> Set<MessageRef> {
        guard !refs.isEmpty else { return [] }
        let filter = Self.inboxMessageFilter(try await inboxSplit(), accounts: accounts)
        let scope = Self.accountScope(accounts, column: "m.accountId")
        let pairs = try Self.pairsJSON(refs)
        return try await dbWriter.read { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT m.accountId AS accountId, m.id AS id FROM message m
                WHERE \(filter.sql)
                  AND \(scope.clause)
                  AND (m.accountId, m.id) IN (SELECT json_extract(value, '$[0]'), json_extract(value, '$[1]')
                                              FROM json_each(?))
                """, arguments: StatementArguments(filter.arguments) + StatementArguments(scope.arguments)
                    + [pairs])
            return Set(rows.map { MessageRef(accountId: $0["accountId"], id: $0["id"]) })
        }
    }

    /// The Inbox, threaded. `threadSummaries(inLabel: "INBOX")` plus the split clause: a thread is in
    /// the Inbox when any of its messages qualifies, the rule every label mailbox uses.
    public func threadSummariesInInbox(accounts: Set<String>, limit: Int? = nil) async throws -> [ThreadSummary] {
        let selection = Self.inboxThreadIDsSQL(try await inboxSplit(), accounts: accounts)
        return try await summariesViaSQL(threadIDsSQL: selection.sql, arguments: StatementArguments(selection.arguments),
                                         accounts: accounts, limit: limit)
    }

    /// The Inbox, one row per message. `messageSummaries(inLabel: "INBOX")` plus the split clause.
    public func messageSummariesInInbox(accounts: Set<String>, limit: Int? = nil) async throws -> [MessageSummary] {
        let filter = Self.inboxMessageFilter(try await inboxSplit(), accounts: accounts)
        return try await messageSummaries(where: filter.sql, arguments: StatementArguments(filter.arguments),
                                          accounts: accounts, limit: limit)
    }

    /// The Inbox badge with threading on: `unreadThreadCounts(accounts:)["INBOX"]`, plus the split
    /// clause on the message that puts the thread in the Inbox. The unread rule is not re-typed here:
    /// it is `unreadLiveCTE`, the same fragment `unreadThreadCountsSQL` uses, so with nothing split the
    /// two agree exactly and a later change to the rule reaches both.
    public func unreadInboxThreadCount(accounts: Set<String>) async throws -> Int {
        let split = try await inboxSplit()
        let uScope = Self.accountScope(accounts, column: "u.accountId")
        let mScope = Self.accountScope(accounts, column: "m.accountId")
        let exclusion = Self.inboxCategoryExclusion(split, accounts: accounts,
                                                    messageID: "m.id", accountID: "m.accountId")
        // Arguments in the order their `?` marks appear: the CTE's scope, the outer scope, the label,
        // the clause.
        let arguments = uScope.arguments + mScope.arguments + ["INBOX"] + exclusion.arguments
        return try await dbWriter.read { db in
            try Int.fetchOne(db, sql: """
                WITH \(Self.unreadLiveCTE(uScope: uScope.clause))
                SELECT COUNT(DISTINCT m.accountId || char(1) || m.threadId)
                FROM message m
                JOIN message_label ml ON ml.messageId = m.id AND ml.accountId = m.accountId
                WHERE \(mScope.clause)
                  AND ml.labelId = ?
                  AND NOT EXISTS (SELECT 1 FROM message_label t
                                  WHERE t.messageId = m.id AND t.accountId = m.accountId AND t.labelId = 'TRASH')\(exclusion.clause)
                  AND (m.accountId, m.threadId) IN (SELECT accountId, threadId FROM unread_live)
                """, arguments: StatementArguments(arguments)) ?? 0
        }
    }

    /// The Inbox badge with threading off: `unreadMessageCounts(accounts:)["INBOX"]`, plus the clause.
    public func unreadInboxMessageCount(accounts: Set<String>) async throws -> Int {
        let split = try await inboxSplit()
        let scope = Self.accountScope(accounts, column: "ml.accountId")
        let exclusion = Self.inboxCategoryExclusion(split, accounts: accounts,
                                                    messageID: "ml.messageId", accountID: "ml.accountId")
        let arguments = scope.arguments + ["INBOX"] + exclusion.arguments
        return try await dbWriter.read { db in
            try Int.fetchOne(db, sql: """
                SELECT COUNT(*) FROM message_label ml
                JOIN message_label u ON u.messageId = ml.messageId AND u.accountId = ml.accountId AND u.labelId = 'UNREAD'
                WHERE \(scope.clause) AND ml.labelId = ?
                  AND NOT EXISTS (SELECT 1 FROM message_label t
                                  WHERE t.messageId = ml.messageId AND t.accountId = ml.accountId AND t.labelId = 'TRASH')\(exclusion.clause)
                """, arguments: StatementArguments(arguments)) ?? 0
        }
    }
}
