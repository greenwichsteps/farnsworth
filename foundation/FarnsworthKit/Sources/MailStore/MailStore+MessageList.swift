import Foundation
import GRDB

/// Unthreaded list queries (GRE-448 §6.2). Each mirrors a threaded query in `MailStore+Read.swift`,
/// applies the same membership rule to each MESSAGE, and returns one `MessageSummary` per message.
///
/// There is no aggregation, so unlike `summariesViaSQL` there is no Swift oracle to keep in parity:
/// each query is two reads in one transaction, the messages and then their labels.
extension MailStore {
    /// A label mailbox, one row per message. Mirrors `threadSummaries(inLabel:)`, trash exclusion and
    /// all: see its doc for why a trashed message must not qualify (GRE-476).
    /// `accounts` has no default (GRE-205): see the private `messageSummaries(where:...)` helper.
    public func messageSummaries(inLabel labelID: String, accounts: Set<String>, limit: Int? = nil) async throws -> [MessageSummary] {
        let filter = Self.labelMessageFilter(labelID)
        return try await messageSummaries(where: filter.sql, arguments: StatementArguments(filter.arguments),
                                          accounts: accounts, limit: limit)
    }

    /// The filter behind `messageSummaries(inLabel:)`, lifted out for the same reason as
    /// `labelThreadIDsSQL`: the split Inbox (GRE-384) builds on it, and is it exactly when unsplit.
    ///
    /// Every label test in this file matches the PAIR `(m.accountId, m.id)`, never `m.id` alone: two
    /// accounts can hold the same message id, and a bare match let one account's label row list the
    /// other account's copy (`CompositeKeyListTests`).
    static func labelMessageFilter(_ labelID: String, correlated: Bool = false) -> (sql: String, arguments: [String]) {
        ("""
            \(labelled("?", correlated: correlated))\(Self.trashExclusion(for: labelID, messageID: "m.id", accountID: "m.accountId"))
            """, [labelID])
    }

    /// `m` carries the label `labelSQL` (a `?` or a quoted literal), matched on the account AND the id.
    ///
    /// `correlated` asks the question per row instead (review, 2026-09-30). The IN form is what the
    /// lists want, but SQLite materialises it by SCANNING `message_label` (its index leads with
    /// `accountId`, which the subquery does not name). For `arrivals`, which looks at a handful of
    /// rows newer than a watermark, that scan was the whole cost: ~100 ms a sync on 62k messages.
    static func labelled(_ labelSQL: String, correlated: Bool = false) -> String {
        correlated
            ? "EXISTS (SELECT 1 FROM message_label x WHERE x.accountId = m.accountId AND x.messageId = m.id AND x.labelId = \(labelSQL))"
            : "(m.accountId, m.id) IN (SELECT x.accountId, x.messageId FROM message_label x WHERE x.labelId = \(labelSQL))"
    }

    /// All Mail: every message carrying neither TRASH nor SPAM.
    /// `accounts` has no default (GRE-205): see the private `messageSummaries(where:...)` helper.
    public func messageSummariesAllMail(accounts: Set<String>, limit: Int? = nil) async throws -> [MessageSummary] {
        try await messageSummaries(where: Self.allMailMessageFilter, arguments: [], accounts: accounts, limit: limit)
    }

    /// A category tab: Inbox messages carrying that category. Primary is Inbox messages carrying none of
    /// the other four, which is how `threadSummaries(inCategory:)` defines it per message too. The other
    /// tabs exclude trashed mail as the Inbox does (GRE-384). Primary has NO trash exclusion: that is
    /// pre-existing, Primary is not reachable from the sidebar as a tab of its own, and the threaded twin
    /// (`threadSummaries(inCategory:)`) is deliberately the same (`MessagePageParityTests` pins it).
    /// `accounts` has no default (GRE-205): see the private `messageSummaries(where:...)` helper.
    public func messageSummaries(inCategory category: MailCategory, accounts: Set<String>, limit: Int? = nil) async throws -> [MessageSummary] {
        let inInbox = Self.labelled("'INBOX'")
        switch category {
        case .primary:
            return try await messageSummaries(where: """
                \(inInbox)
                  AND NOT EXISTS (SELECT 1 FROM message_label x WHERE x.messageId = m.id AND x.accountId = m.accountId
                                  AND x.labelId IN ('CATEGORY_SOCIAL','CATEGORY_PROMOTIONS','CATEGORY_UPDATES','CATEGORY_FORUMS'))
                """, arguments: [], accounts: accounts, limit: limit)
        default:
            return try await messageSummaries(where: """
                \(inInbox)
                  AND \(Self.labelled("?"))\(Self.trashExclusion(for: "INBOX", messageID: "m.id", accountID: "m.accountId"))
                """, arguments: [category.labelID], accounts: accounts, limit: limit)
        }
    }

    /// Unread INBOX mail that arrived after `date`, for new-message notifications (GRE-385).
    ///
    /// Scoped three ways, and each exclusion is a thing the user would resent being told about: only
    /// the INBOX, because mail filtered straight to a label is mail they arranged not to be
    /// interrupted by; only UNREAD, so a message already read in Gmail web on the phone does not
    /// announce itself on the Mac; and only newer than `date`, which the app sets to its own launch
    /// time so 108 messages that were already waiting do not arrive as 108 banners. `accounts` adds a
    /// fourth (GRE-205), with no default: see the private `messageSummaries(where:...)` helper.
    ///
    /// Trashed mail is excluded by the shared rule, same as every other Inbox query (GRE-476).
    ///
    /// `internalDate` is Gmail's own timestamp, so a message delivered late with an older date will
    /// not notify. That is the accepted edge of using a date rather than diffing id sets, and the
    /// trade is deliberate: an id diff also fires when something is marked UNREAD again in Gmail,
    /// which is not new mail arriving.
    ///
    /// "The Inbox" is the Inbox the list shows (GRE-384 final review M1): the filter is
    /// `inboxMessageFilter`, the one `messageSummariesInInbox` uses, so mail an account splits out to a
    /// category tab neither announces itself as Inbox mail nor is opened into an Inbox that does not
    /// list it, and the Dock badge (the sidebar's split Inbox count) agrees with what notifies. With
    /// nothing split the filter is exactly the INBOX label plus the trash rule, as before.
    public func unreadInboxMessages(arrivedAfter date: Date, accounts: Set<String>) async throws -> [MessageSummary] {
        let inbox = Self.inboxMessageFilter(try await inboxSplit(), accounts: accounts, correlated: true)
        return try await arrivals(after: date, where: """
            \(inbox.sql)
              AND \(Self.labelled("'UNREAD'", correlated: true))
            """, arguments: StatementArguments(inbox.arguments), accounts: accounts)
    }

    /// Unread mail ANYWHERE that arrived after `date`, for an account whose notifications are set to
    /// All Mail rather than Inbox (founder, 2026-09-29): mail a filter skipped the Inbox with, and a
    /// split Inbox's category tabs, included. Still never spam or trash (`allMailMessageFilter`), and
    /// never drafts or your own sent mail, which are not mail arriving, UNLESS the sent message is also
    /// in the Inbox (mail to yourself, or to a list you are on): that one the Inbox setting announces,
    /// so All Mail must too, or it would not be the wider of the two (review, 2026-09-30). Otherwise
    /// the same rules as `unreadInboxMessages` above: UNREAD, newer than `date`, `accounts` with no
    /// default.
    public func unreadMessages(arrivedAfter date: Date, accounts: Set<String>) async throws -> [MessageSummary] {
        try await arrivals(after: date, where: Self.allMailArrivalsFilter, arguments: [], accounts: accounts)
    }

    /// `unreadMessages`'s filter, named so the plan test explains exactly what runs.
    static let allMailArrivalsFilter = """
            \(MailStore.allMailMessageFilter)
              AND NOT EXISTS (SELECT 1 FROM message_label y
                              WHERE y.messageId = m.id AND y.accountId = m.accountId AND y.labelId = 'DRAFT')
              AND (NOT EXISTS (SELECT 1 FROM message_label y
                               WHERE y.messageId = m.id AND y.accountId = m.accountId AND y.labelId = 'SENT')
                   OR EXISTS (SELECT 1 FROM message_label y
                              WHERE y.messageId = m.id AND y.accountId = m.accountId AND y.labelId = 'INBOX'))
              AND \(MailStore.labelled("'UNREAD'", correlated: true))
        """

    /// The row read behind both arrival queries, exposed so a plan test explains the statement that
    /// runs: the date index walked from the watermark, so only mail newer than it is looked at. The
    /// account scope is `+`-prefixed so it filters those rows rather than driving the plan (the
    /// 2026-09-29 Inbox lesson), and every label test in `filter` must be the correlated form.
    static func arrivalRowsSQL(where filter: String, scope: String) -> String {
        """
        SELECT m.* FROM message m INDEXED BY message_on_internalDate
        WHERE m.internalDate > ? AND \(scope) AND \(filter)
        ORDER BY m.internalDate DESC, m.id DESC
        """
    }

    /// Unread arrivals newer than `date` matching `filter`, newest first, with their labels. Its own
    /// read rather than `messageSummaries(where:)` because it walks from a watermark rather than taking a
    /// page; the labels are read the same way, by exactly the rows' (account, id) pairs.
    private func arrivals(after date: Date, where filter: String, arguments: StatementArguments,
                          accounts: Set<String>) async throws -> [MessageSummary] {
        try await dbWriter.read { db in
            let scope = Self.accountScope(accounts, column: "+m.accountId")
            let messages = try Message.fetchAll(db, sql: Self.arrivalRowsSQL(where: filter, scope: scope.clause),
                                                arguments: [date] + StatementArguments(scope.arguments) + arguments)
            return try Self.summaries(of: messages, in: db)
        }
    }

    /// The labels of exactly these (account, id) pairs: a primary-key probe per pair, so the cost is the
    /// rows read, never the mailbox. Exposed so `IndexPlanTests` explains the statement that runs.
    static let labelsOfPairsSQL = """
        SELECT ml.accountId AS accountId, ml.messageId AS messageId, ml.labelId AS labelId
        FROM json_each(?) j CROSS JOIN message_label ml
          ON ml.accountId = json_extract(j.value, '$[0]') AND ml.messageId = json_extract(j.value, '$[1]')
        """

    /// `messages` as summaries, each with ITS OWN labels, read by the pair (`labelsOfPairsSQL`). Keyed
    /// by the pair, never the bare id: two accounts can hold the same message id, and with both in scope
    /// a bare key would give one account's copy the other's labels (`MessagePageParityTests`).
    static func summaries(of messages: [Message], in db: Database) throws -> [MessageSummary] {
        guard !messages.isEmpty else { return [] }
        let pairs = try pairsJSON(messages.map { MessageRef(accountId: $0.accountId, id: $0.id) })
        var labels: [String: Set<String>] = [:]
        for row in try Row.fetchAll(db, sql: labelsOfPairsSQL, arguments: [pairs]) {
            let accountID: String = row["accountId"], messageID: String = row["messageId"], labelID: String = row["labelId"]
            labels[accountScopedKey(accountID, messageID), default: []].insert(labelID)
        }
        return messages.map { m in
            MessageSummary(accountId: m.accountId, id: m.id, threadId: m.threadId, subject: m.subject, sender: m.sender,
                           snippet: m.snippet, date: m.internalDate,
                           labelIds: labels[accountScopedKey(m.accountId, m.id)] ?? [],
                           hasAttachments: m.hasAttachments)
        }
    }

    /// Exactly these (account, id) pairs, newest first. Backs search results in both modes (§8.1) now
    /// that a hit carries its own account (GRE-205 bare-id scoping). The ids-based predecessor of this
    /// method (`messageSummaries(ids:accounts:)`) matched a bare id against every account IN `accounts`,
    /// so a hit that matched only account B could also surface account A's unrelated message sharing
    /// that id (`CollidingIdentityTests`); it had no production caller once `LiveSearch` and
    /// `MailListModel.searchRows` moved onto this pair-based form, and was deleted in Task 8. Matching
    /// the PAIR closes that. `accounts` stays as the same defense-in-depth every other query here
    /// applies: a pair outside it is skipped even though it is one of `refs`, in case a seam ever hands
    /// back a hit for an account nobody asked about. A pair absent from the store is skipped, same as an
    /// unknown id always was.
    public func messageSummaries(refs: [MessageRef], accounts: Set<String>) async throws -> [MessageSummary] {
        guard !refs.isEmpty else { return [] }
        let pairsJSON = try Self.pairsJSON(refs)
        return try await messageSummaries(where: """
            (m.accountId, m.id) IN (SELECT json_extract(value, '$[0]'), json_extract(value, '$[1]') FROM json_each(?))
            """, arguments: [pairsJSON], accounts: accounts)
    }

    static let allMailMessageFilter = """
        NOT EXISTS (SELECT 1 FROM message_label x
                    WHERE x.messageId = m.id AND x.accountId = m.accountId AND x.labelId IN ('TRASH', 'SPAM'))
        """

    /// The row query every list above issues, exposed so `IndexPlanTests` explains the SQL production
    /// runs rather than a copy of it.
    ///
    /// Date ties break by `id DESC`, where the threaded lists use `id ASC`, and the index forces that:
    /// SQLite walks `message_on_internalDate (internalDate, id)` backwards only when both terms run the
    /// same way, and mixed directions sort every tie group in a temp B-tree (measured, SQLite 3.51.0).
    /// NULL dates come last in a descending scan, matching the threaded lists' nil-as-`distantPast`.
    static func messageRowsSQL(where filter: String) -> String {
        """
        SELECT m.* FROM message m
        WHERE \(filter)
        ORDER BY m.internalDate DESC, m.id DESC
        """
    }

    /// `limit` keeps only the newest N messages (GRE-182): the page. Every route the app takes passes one
    /// (`MailListModel` asks for one row past its 300-row page, raised a page at a time).
    ///
    /// **A page costs the page, not the mailbox** (store audit F1, 2026-10-14). Two things made it cost
    /// the mailbox: All Mail took 1.0-1.6 s a page and IMPORTANT 0.5-0.9 s on a 200k store with real
    /// label density, every list load and reload, in Messages mode only.
    /// - The account scope is `+m.accountId`, the `scopedSelection` lesson of 2026-09-29: for All Mail a
    ///   bare `m.accountId IN (...)` let the planner start from `message_on_accountId`, read every
    ///   message of the account, probe each and sort them all in a temp B-tree before the LIMIT applied.
    ///   With the `+` the date index (`message_on_internalDate`) drives, already in the list's order, and
    ///   the walk stops at the limit (`IndexPlanTests`). The trade: a scope holding only a small or
    ///   old account now walks the date index past every other account's newer mail before its page
    ///   fills (review, 2026-10-14: a 500-message account below 200k newer messages, 1.3 ms with the bare
    ///   scope, 34 ms with the `+`), which is the same trade `newestAllMailThreads` makes. A label mailbox still starts from its label rows
    ///   and sorts its members (IMPORTANT ~140 ms a page on 200k): walking the date index instead wins
    ///   for dense labels and loses badly for sparse ones (measured; choosing by label size is store audit F4, open).
    /// - The labels are read by the page's own (account, id) pairs (`summaries(of:in:)`), not by
    ///   re-running the whole filter over a join with every label row of the account. That re-run was
    ///   chosen when lists were unpaged and "All Mail is too many ids to bind"; the pairs travel as ONE
    ///   bound JSON string, so their number is not limited by SQLite's bound-variable cap either.
    ///
    /// `accounts` has no default (GRE-205). A message ROW is never ambiguous, since its own `accountId`
    /// column, part of its composite key, makes every entry in `messages` distinct even when two
    /// accounts share a bare id. The labels are matched and keyed by the PAIR for the same reason
    /// `summariesViaSQL` keys its per-thread maps that way.
    func messageSummaries(where filter: String, arguments: StatementArguments, accounts: Set<String>,
                          limit: Int? = nil) async throws -> [MessageSummary] {
        let page = Self.messagePageSQL(where: filter, arguments: arguments, accounts: accounts, limit: limit)
        return try await dbWriter.read { db in
            try Self.summaries(of: Message.fetchAll(db, sql: page.sql, arguments: page.arguments), in: db)
        }
    }

    /// The row statement `messageSummaries(where:...)` runs, scope and limit included, so
    /// `IndexPlanTests` plans exactly it.
    static func messagePageSQL(where filter: String, arguments: StatementArguments, accounts: Set<String>,
                               limit: Int?) -> (sql: String, arguments: StatementArguments) {
        let scope = accountScope(accounts, column: "+m.accountId")
        let sql = messageRowsSQL(where: "\(filter) AND \(scope.clause)") + (limit.map { "\nLIMIT \(max(0, $0))" } ?? "")
        return (sql, arguments + StatementArguments(scope.arguments))
    }
}
