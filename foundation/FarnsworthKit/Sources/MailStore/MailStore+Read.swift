import Foundation
import GRDB

extension MailStore {
    /// A SQL fragment restricting a query to a set of accounts, with its arguments (GRE-205).
    ///
    /// **The clause is ALWAYS emitted, even when the set is every account the store knows.** Skipping
    /// it for the "all" case would leave the predicate unexercised on the commonest path, which is
    /// precisely how a defaulted `accountId` hid a single-account sidebar. The cost is one redundant
    /// `IN` on a leading-column index; the benefit is that every test of the unified view is also a
    /// test of the scoping.
    ///
    /// An EMPTY set yields `0`, which matches nothing. That is deliberate: a scope naming an account
    /// that has been removed must show no mail, never all mail.
    static func accountScope(_ accounts: Set<String>, column: String) -> (clause: String, arguments: [String]) {
        let ids = accounts.sorted()   // sorted so clause and arguments stay in step, and so it is stable in a plan
        guard !ids.isEmpty else { return ("0", []) }
        let marks = ids.map { _ in "?" }.joined(separator: ", ")
        return ("\(column) IN (\(marks))", ids)
    }

    /// A composite key for a per-thread or per-message lookup dictionary (GRE-205): a bare thread or
    /// message id STRING can exist in two different accounts (composite keys allow it, and Gmail ids
    /// are time-derived rather than random, so a collision is reachable rather than theoretical), so
    /// keying by the bare id merges two accounts' data into one entry. `\u{1}` (a control character)
    /// separates the two halves, on the assumption that neither an account id nor a Gmail id ever
    /// contains one.
    static func accountScopedKey(_ accountId: String, _ id: String) -> String {
        "\(accountId)\u{1}\(id)"
    }

    /// `refs` as `[accountId, id]` JSON pairs, for a `json_each` filter over an exact set of pairs
    /// (GRE-205). Built in Swift here, unlike `summariesViaSQL`'s own pairs below: those start as SQL
    /// rows and can number in the tens of thousands, so they are kept inside SQLite
    /// (`json_group_array`) to avoid a Swift-side `JSONEncoder` pass over all of them. These start as a
    /// search's already-capped matches (`LiveSearch.resultLimit`, at most 200) or one page of a
    /// Messages-mode list (`summaries(of:in:)`, a few thousand at the deepest page measured), so encoding
    /// them here costs little: the whole 3,001-row All Mail page, labels and all, measured ~16 ms.
    static func pairsJSON(_ refs: [MessageRef]) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: refs.map { [$0.accountId, $0.id] })
        return String(decoding: data, as: UTF8.self)
    }

    /// A label mailbox. A TRASHED message never puts its thread in one (GRE-476).
    ///
    /// Gmail's label mailboxes exclude trashed mail, and ours did not, because this is a plain label
    /// join. Trashing a DRAFT exposed it: Gmail keeps BOTH labels on a trashed draft (`["DRAFT",
    /// "TRASH"]`, probed against the live account 2026-09-18), so the thread stayed in Drafts forever,
    /// where clicking it reopened the draft the user had just thrown away and one keystroke of autosave
    /// would `createDraft` it back (founder report plus whole-branch review, 2026-09-18).
    ///
    /// The Trash mailbox is exempt, or it would exclude the only thing it is meant to show. SPAM is
    /// deliberately NOT excluded here: `moveToSpam` already removes INBOX, so no reachable state needs
    /// it, and widening this to a second label would change every mailbox for no reported defect.
    ///
    /// Note what this does NOT change: a thread that qualifies is still summarized over ALL its
    /// messages, trashed ones included, so its count and snippet can still reflect a trashed message.
    /// `accounts` has no default (GRE-205): see `summariesViaSQL` for what a default hid before.
    public func threadSummaries(inLabel labelID: String, accounts: Set<String>, limit: Int? = nil) async throws -> [ThreadSummary] {
        let selection = Self.labelThreadIDsSQL(labelID)
        return try await summariesViaSQL(threadIDsSQL: selection.sql, arguments: StatementArguments(selection.arguments),
                                         accounts: accounts, showingTrash: labelID == "TRASH", limit: limit)
    }

    /// The thread selection behind `threadSummaries(inLabel:)`, lifted out so the Inbox under a
    /// Categorized Inbox (GRE-384) BUILDS ON this statement rather than re-typing it: with nothing
    /// split, `inboxThreadIDsSQL` returns exactly this, which a test pins by comparing the two.
    ///
    /// It selects `(accountId, threadId)` PAIRS, and the label join matches the message's account as
    /// well as its id (`CompositeKeyListTests`). Two accounts can hold the same message id and the
    /// same thread id, so a bare `messageId` join lets one account's label row list the other
    /// account's copy, and a bare `threadId` selection lets one account's qualifying message pull the
    /// other account's same-named thread into the list. `summariesViaSQL` matches on the pair.
    static func labelThreadIDsSQL(_ labelID: String) -> (sql: String, arguments: [String]) {
        ("""
            SELECT DISTINCT message.accountId AS accountId, message.threadId AS threadId FROM message
            JOIN message_label ON message_label.messageId = message.id AND message_label.accountId = message.accountId
            WHERE message_label.labelId = ?\(Self.trashExclusion(for: labelID, messageID: "message.id", accountID: "message.accountId"))
            """, [labelID])
    }

    /// Which of a thread's MESSAGES the summary is allowed to describe (GRE-484).
    ///
    /// `trashExclusion` below decides which THREADS belong to a mailbox. This decides which of their
    /// messages the aggregates may see, and it has to exist because the two are different questions:
    /// a thread qualifies for the Inbox through its untrashed messages, and then every field —
    /// `messageCount`, `participants`, `snippet`, `latestDate`, `unreadCount`, `draftCount` — used to
    /// aggregate over ALL of them, trashed ones included. The row therefore described mail the
    /// conversation deliberately hides: a count larger than the conversation shows, a participant who
    /// is not in it, and preview text and a timestamp from a message you cannot find by clicking.
    ///
    /// It INVERTS in the Trash, exactly as `ReadingPaneModel.shown` does, because the Trash
    /// conversation consists of trashed messages rather than hiding them. That symmetry is the point:
    /// the list and the pane now answer the same question the same way.
    /// `nil` means NO filter. Nothing uses it today and the parameter exists only so a future caller
    /// has to say so deliberately.
    ///
    /// SEARCH was exempted when this landed, on the reasoning that a search selects MESSAGES so its
    /// rows should describe whatever matched. That was wrong, and the founder found it within
    /// minutes: a search row read "4" over a conversation the pane then showed one message of,
    /// because the other three were trashed drafts. It reintroduced the exact broken promise this
    /// rule exists to remove, in the one surface left unfiltered. Gmail's own search excludes Trash
    /// and Spam by default, so filtering is also the more familiar behaviour.
    ///
    /// `messageID` and `accountID` name the candidate message's columns. Both are required: the TRASH
    /// row must belong to the SAME account's copy, or a trashed message in one account hides (or, in
    /// the Trash, shows) the other account's copy sharing its id. Pass them QUALIFIED
    /// (`message.accountId`, never a bare `accountId`): inside this subquery a bare `accountId`
    /// resolves to `vis.accountId` and the condition silently becomes always true.
    static func visibleMessages(showingTrash: Bool?, messageID: String, accountID: String) -> String {
        guard let showingTrash else { return "" }
        let exists = "EXISTS (SELECT 1 FROM message_label vis WHERE vis.messageId = \(messageID) AND vis.accountId = \(accountID) AND vis.labelId = 'TRASH')"
        return showingTrash ? "\n  AND \(exists)" : "\n  AND NOT \(exists)"
    }

    /// The clause that stops a trashed message qualifying its thread or itself for a label mailbox.
    /// Empty for the Trash mailbox itself. `messageID` is the SQL expression naming the message column,
    /// which differs between the threaded (`message.id`) and unthreaded (`m.id`) queries. `accountID`
    /// names the same message's account column, and is load-bearing: matched on the id alone, one
    /// account's TRASH row hid the other account's copy of a shared message id from the Inbox, its
    /// label mailboxes and its category tabs (`CompositeKeyListTests`).
    static func trashExclusion(for labelID: String, messageID: String, accountID: String) -> String {
        guard labelID != "TRASH" else { return "" }
        return """
            \n  AND NOT EXISTS (SELECT 1 FROM message_label trashed
                              WHERE trashed.messageId = \(messageID) AND trashed.accountId = \(accountID)
                                AND trashed.labelId = 'TRASH')
            """
    }

    /// All Mail: every thread with at least one message outside Trash/Spam (Gmail's
    /// "All Mail" semantics — inbox, sent, archived, and labeled mail all included).
    /// `accounts` has no default (GRE-205): see `summariesViaSQL` for what a default hid before.
    ///
    /// A LIMITED read (every list the app shows) chooses its threads by walking the date index,
    /// `newestAllMailThreads`, and only then describes them; see there for why. Unlimited, or when the
    /// walk cannot decide, it is the aggregate over `allMailThreadIDsSQL` it always was.
    public func threadSummariesAllMail(accounts: Set<String>, limit: Int? = nil) async throws -> [ThreadSummary] {
        try await dbWriter.read { db in
            if let limit, limit > 0, let refs = try Self.newestAllMailThreads(db, accounts: accounts, limit: limit) {
                return try Self.summariesViaSQL(db, threadIDsSQL: Self.pairsSelectionSQL,
                                                arguments: [try Self.pairsJSON(refs)], accounts: accounts)
            }
            return try Self.summariesViaSQL(db, threadIDsSQL: Self.allMailThreadIDsSQL, arguments: [],
                                            accounts: accounts, limit: limit)
        }
    }

    /// All Mail's threads: every one with a message outside Trash and Spam. What the aggregate ranks
    /// when unlimited, and the reference the walk below is tested against (`AllMailWalkParityTests`).
    static let allMailThreadIDsSQL = """
        SELECT DISTINCT message.accountId AS accountId, message.threadId AS threadId FROM message
        WHERE NOT EXISTS (
            SELECT 1 FROM message_label
            WHERE message_label.messageId = message.id AND message_label.accountId = message.accountId
              AND message_label.labelId IN ('TRASH', 'SPAM'))
        """

    /// `(accountId, threadId)` pairs from one JSON array parameter, as `threadSummaries(refs:)` reads them.
    static let pairsSelectionSQL = """
        SELECT json_extract(value, '$[0]') AS accountId, json_extract(value, '$[1]') AS threadId
        FROM json_each(?)
        """

    /// All Mail's newest `limit` threads, found by walking `message_on_internalDate` newest first
    /// (GRE-529, founder 2026-09-29: "All Mail feels a bit slow").
    ///
    /// The aggregate ranks every thread in the mailbox before it can keep any: `MAX(internalDate)`
    /// grouped over all 112,809 of the founder's threads, ~350 ms for every page and every reload,
    /// whatever the limit. But a thread's newest visible message is simply the FIRST of its messages a
    /// newest-first walk meets, so walking the date index and stopping once `limit` threads are known
    /// gives the same page having read a few hundred rows. Measured on a copy of the founder's store,
    /// warm, identical pairs at every limit tried: 301 threads 345 ms to 0.6 ms (334 rows walked),
    /// 3,301 threads 376 ms to 7.3 ms. No column, so nothing to migrate or keep in step on writes.
    ///
    /// It must give EXACTLY the aggregate's answer, and three places need care:
    /// - **Visibility.** The aggregate ranks by the newest message outside the Trash (`visibleMessages`)
    ///   but lists a thread only if some message is outside Trash AND Spam. So the walk skips trashed
    ///   messages, lets a spam message set a thread's date, and admits the thread only on a non-spam
    ///   one. A thread met so far only through spam is checked directly at the end, since its admitting
    ///   message may be older than anything the walk read.
    /// - **Ties.** The page is cut in `latest DESC, threadId ASC, accountId ASC` order. The walk meets
    ///   equal dates in index order, not that one, so it reads on through every message dated the same
    ///   as the `limit`-th thread before it cuts, then sorts in the page's own order.
    /// - **No date.** A message with no `internalDate` ranks last in the aggregate and is never met by
    ///   the walk. When fewer than `limit` dated threads exist the walk returns nil and the aggregate
    ///   decides, so those threads are placed exactly as before.
    ///
    /// Ids compare as Swift strings and as SQLite BINARY bytes on the two sides; Gmail's thread ids and
    /// our account ids are ASCII, where the two orders agree.
    static func newestAllMailThreads(_ db: Database, accounts: Set<String>, limit: Int) throws -> [MessageRef]? {
        // `+`: the scope must not become the index the walk runs on (see `scopedSelection`).
        let scope = accountScope(accounts, column: "+m.accountId")
        let cursor = try Row.fetchCursor(db, sql: Self.allMailWalkSQL(scope: scope.clause),
                                         arguments: StatementArguments(scope.arguments))
        struct Pair: Hashable { let account: String; let thread: String }
        var latest: [Pair: Date] = [:]   // a thread's newest visible message: the first the walk meets
        var met: [Pair] = []
        var admitted = Set<Pair>()       // has a message outside Trash and Spam
        var boundary: Date?              // the `limit`-th admitted thread's date, once known
        while let row = try cursor.next() {
            let date: Date = row["date"]
            if let boundary, date < boundary { break }   // every thread dated >= it has been met
            let pair = Pair(account: row["accountId"], thread: row["threadId"])
            if latest[pair] == nil { latest[pair] = date; met.append(pair) }
            if !(row["spam"] as Bool) { admitted.insert(pair) }
            if boundary == nil, admitted.count >= limit {
                boundary = admitted.map { latest[$0]! }.sorted(by: >)[limit - 1]
            }
        }
        guard let boundary else { return nil }
        for pair in met where !admitted.contains(pair) && latest[pair]! >= boundary {
            let hasMail = try Bool.fetchOne(db, sql: """
                SELECT EXISTS (SELECT 1 FROM message m WHERE m.accountId = ? AND m.threadId = ?
                    AND NOT EXISTS (SELECT 1 FROM message_label l WHERE l.accountId = m.accountId
                                    AND l.messageId = m.id AND l.labelId IN ('TRASH', 'SPAM')))
                """, arguments: [pair.account, pair.thread]) ?? false
            if hasMail { admitted.insert(pair) }
        }
        return admitted.sorted { a, b in
            let la = latest[a]!, lb = latest[b]!
            if la != lb { return la > lb }
            return a.thread != b.thread ? a.thread < b.thread : a.account < b.account
        }.prefix(limit).map { MessageRef(accountId: $0.account, id: $0.thread) }
    }

    /// The walk's statement, lifted out so `IndexPlanTests` plans the one that runs: every dated,
    /// untrashed message newest first, each saying whether it is spam.
    static func allMailWalkSQL(scope: String) -> String {
        """
        SELECT m.accountId AS accountId, m.threadId AS threadId, m.internalDate AS date,
               EXISTS (SELECT 1 FROM message_label s WHERE s.accountId = m.accountId AND s.messageId = m.id
                       AND s.labelId = 'SPAM') AS spam
        FROM message m
        WHERE \(scope) AND m.internalDate IS NOT NULL
          AND NOT EXISTS (SELECT 1 FROM message_label t WHERE t.accountId = m.accountId AND t.messageId = m.id
                          AND t.labelId = 'TRASH')
        ORDER BY m.internalDate DESC
        """
    }

    /// Summaries for an exact set of (account, thread) pairs, newest first. Backs search's conversation
    /// mode now that a hit carries its own account (GRE-205 bare-id scoping). The ids-based predecessor
    /// of this method (`threadSummaries(ids:accounts:)`) matched a bare thread id against every account
    /// IN `accounts`, so a search that collapsed to thread "T" in account B also pulled in account A's
    /// unrelated thread "T" whenever A was in scope too (`CollidingIdentityTests`); it had no production
    /// caller once `LiveSearch` and `MailListModel.searchRows` moved onto this pair-based form, and was
    /// deleted in Task 8. `refs` already names the exact pair `SearchCollapse` derived, so no join
    /// through `message` is needed to find it, only to aggregate it, which `summariesViaSQL` still does
    /// by treating `refs` as its own `threadIDsSQL` selection.
    ///
    /// `accounts` stays as the same defense-in-depth every other query here applies: a pair outside it
    /// is skipped even though it is one of `refs`, in case a seam ever hands back a hit for an account
    /// nobody asked about. A pair absent from the store is skipped, same as an unknown id always was.
    ///
    /// `showingTrash` is the mailbox's own (`threadSummaries(labelID:)`): true describes each conversation
    /// by its trashed messages, so a conversation wholly in Trash has a summary for the Trash list.
    public func threadSummaries(refs: [MessageRef], accounts: Set<String>,
                                showingTrash: Bool? = false) async throws -> [ThreadSummary] {
        guard !refs.isEmpty else { return [] }
        let pairsJSON = try Self.pairsJSON(refs)
        return try await summariesViaSQL(threadIDsSQL: """
            SELECT json_extract(value, '$[0]') AS accountId, json_extract(value, '$[1]') AS threadId
            FROM json_each(?)
            """, arguments: [pairsJSON], accounts: accounts, showingTrash: showingTrash)
    }

    /// `accounts` has no default (GRE-205): see `summariesViaSQL` for what a default hid before.
    ///
    /// A tab excludes TRASHED mail, as the Inbox does (GRE-384): a trashed Inbox message carrying
    /// `CATEGORY_SOCIAL` is hidden from the Inbox by `trashExclusion`, so a Social tab that still
    /// listed it would show mail that is in no other list. `.primary` is left as it was: under a
    /// Categorized Inbox the Primary list is the Inbox itself (`threadSummariesInInbox`).
    public func threadSummaries(inCategory category: MailCategory, accounts: Set<String>, limit: Int? = nil) async throws -> [ThreadSummary] {
        let threadIDsSQL: String
        let args: StatementArguments
        switch category {
        case .primary:
            threadIDsSQL = """
                SELECT DISTINCT m.accountId AS accountId, m.threadId AS threadId FROM message m
                WHERE EXISTS (SELECT 1 FROM message_label WHERE messageId = m.id AND accountId = m.accountId AND labelId = 'INBOX')
                  AND NOT EXISTS (SELECT 1 FROM message_label WHERE messageId = m.id AND accountId = m.accountId
                                  AND labelId IN ('CATEGORY_SOCIAL','CATEGORY_PROMOTIONS','CATEGORY_UPDATES','CATEGORY_FORUMS'))
                """
            args = []
        default:
            threadIDsSQL = """
                SELECT DISTINCT m.accountId AS accountId, m.threadId AS threadId FROM message m
                WHERE EXISTS (SELECT 1 FROM message_label WHERE messageId = m.id AND accountId = m.accountId AND labelId = 'INBOX')
                  AND EXISTS (SELECT 1 FROM message_label WHERE messageId = m.id AND accountId = m.accountId AND labelId = ?)\(Self.trashExclusion(for: "INBOX", messageID: "m.id", accountID: "m.accountId"))
                """
            args = [category.labelID]
        }
        return try await summariesViaSQL(threadIDsSQL: threadIDsSQL, arguments: args, accounts: accounts, limit: limit)
    }

    /// Pre-optimization reference implementation: fetch every message of every matching thread and
    /// aggregate in Swift. Retained as the differential-test ORACLE for `summariesViaSQL` (see
    /// SummariesParityTests) — it defines the exact behavior the SQL path must reproduce. Not used in
    /// production (the public methods above call the SQL path); do not delete without dropping the oracle.
    func summariesViaSwift(threadIDsSQL: String, arguments: StatementArguments,
                           showingTrash: Bool? = false) async throws -> [ThreadSummary] {
        try await dbWriter.read { db in
            // The selection yields `(accountId, threadId)` pairs, matched as pairs, and every label
            // lookup below is keyed on `(accountId, messageId)`: the oracle must not share the
            // bare-id collision the SQL path was fixed for (`CompositeKeyListTests`).
            let all = try Message.fetchAll(db, sql: "SELECT * FROM message WHERE (accountId, threadId) IN (\(threadIDsSQL))", arguments: arguments)
            let key = { (m: Message) in Self.accountScopedKey(m.accountId, m.id) }
            let labelKey = { (l: MessageLabel) in Self.accountScopedKey(l.accountId, l.messageId) }
            let allKeys = Set(all.map(key))
            let allLabels = try MessageLabel.filter(all.map(\.id).contains(Column("messageId"))).fetchAll(db)
                .filter { allKeys.contains(labelKey($0)) }
            // The same visibility rule the SQL path applies, in Swift (GRE-484). Filtering the SET
            // here rather than teaching `summarize` about TRASH keeps that function a plain
            // aggregator over whatever it is given, which is what makes it a usable oracle.
            let trashed = Set(allLabels.filter { $0.labelId == "TRASH" }.map(labelKey))
            let messages = showingTrash.map { want in all.filter { trashed.contains(key($0)) == want } } ?? all
            let keys = Set(messages.map(key))
            return Self.summarize(messages: messages, labels: allLabels.filter { keys.contains(labelKey($0)) })
        }
    }

    /// Aggregates one `ThreadSummary` per thread in the DB instead of materializing every message in
    /// Swift: Swift memory is O(threads), not O(messages in the matching threads) — the 200k win (GRE-182).
    /// Four small queries (all restricted to the `(accountId, threadId)` pairs `threadIDsSQL` selects),
    /// assembled in Swift:
    ///   1. scalars + oldest subject + newest snippet (window functions, one row per thread)
    ///   2. unread message counts   3. distinct label unions   4. senders in first-appearance order.
    /// Matches `summariesViaSwift` (the oracle, enforced by SummariesParityTests) for all realistic data.
    /// KNOWN ACCEPTED EDGE: participant dedup here is SQLite BINARY collation (byte equality) vs the oracle's
    /// Swift `Set` (Unicode canonical equivalence), so ONE sender appearing in two normalizations (NFC vs NFD)
    /// within a thread yields a duplicate participant — cosmetic only (no count/thread/data impact), rare
    /// (macOS-NFD meeting Gmail-NFC). See robustness-followups-findings.md; optional fix = normalize senders.
    /// `limit` keeps only the newest N threads (GRE-182).
    ///
    /// The perf harness measured where the cost actually is, and it is not the query plan: All Mail
    /// over 50,000 threads takes 2.28s, of which about 0.30s is this aggregate and roughly 1.5s is
    /// Swift building 50,000 `ThreadSummary` values. Cost is proportional to rows RETURNED, at about
    /// 50 microseconds each, and no index is missing. So the lever is the row count, and a list
    /// nobody has scrolled has no business materialising a whole mailbox.
    ///
    /// The limit WRAPS the caller's thread-id selection rather than being pushed into it, because
    /// every call site spells that selection differently and only this function knows the ordering
    /// the result is finally sorted by. That ordering is repeated here deliberately and must stay in
    /// step with the `sorted` at the end of this function: a page boundary computed in a different
    /// order from the one displayed would drop threads out of the MIDDLE of the list, not off its end.
    ///
    /// `accounts` has no default (GRE-205). **`threadIDsSQL` must select `(accountId, threadId)`
    /// PAIRS** (columns named `accountId` and `threadId`), and the scope is applied to those pairs,
    /// once, before any ranking, so a limited "top N" never spends a slot on an account not in view.
    /// Q1 to Q4 then read only the messages of the chosen pairs, by joining on BOTH columns, so one
    /// account's messages can never describe another account's thread and one account's qualifying
    /// message can never list another account's same-named thread. That second half is what the
    /// bare-`threadId` selection used to get wrong: it scoped the WHICH-threads question to "some
    /// scoped account has this id", so with both accounts in scope account A's Inbox message on "t"
    /// listed account B's archived "t" as well (`CompositeKeyListTests`). Selection and aggregation
    /// are now partitioned by the same pair end to end.
    ///
    /// A thread id STRING can belong to two different accounts (composite keys allow it, and Gmail
    /// ids are time-derived rather than random, so it is reachable rather than theoretical), so every
    /// aggregate below is grouped by the PAIR `(accountId, threadId)`, not by the bare id: otherwise a
    /// unified scope spanning both accounts would silently merge their two threads into one row. The
    /// output `ThreadSummary.id` is still the bare thread id (it carries no account of its own), so two
    /// rows in one result CAN legitimately share an `id`; that is not a bug, it is two accounts' mail.
    /// Narrows a caller's thread selection to the accounts in scope, generically and without needing
    /// to know which alias that caller used (four callers write it three different ways), by wrapping
    /// its OUTPUT rather than rewriting its WHERE clause. Lifted out of `summariesViaSQL` so
    /// `IndexPlanTests` plans the statement that runs.
    ///
    /// **`rawSel` yields `(accountId, threadId)` PAIRS, and everything after matches the pair.** It
    /// used to yield bare thread ids, narrowed to ids "some scoped account has a message under", and
    /// the aggregates then described every scoped account's thread carrying that id. So with both
    /// accounts in scope, account A's Inbox message on thread "t" listed account B's archived (or spam)
    /// thread "t" as a second Inbox row
    /// (`CompositeKeyListTests.testAThreadInOneAccountsInboxDoesNotListTheOtherAccountsSameNamedThread`).
    /// The selection must partition by the pair end to end, not only the aggregates. The scope is
    /// applied HERE, to the pairs, and nowhere else: every query after reads only the messages of the
    /// pairs this yields, so a pair outside the scope cannot reach them.
    ///
    /// **`+accountId`, and the unary plus is load-bearing** (All Mail, founder 2026-09-29). SQLite
    /// pushes this WHERE term down into `rawSel`, and with no `sqlite_stat1` a pushed-down
    /// `accountId IN (...)` made the planner start the selection from `message_on_account_threadId`
    /// on `accountId` alone: every message the account holds, three label probes each, to find a
    /// label mailbox's few threads. The plus leaves the filter's meaning alone and makes it unusable as
    /// an index constraint, so the selection starts from its own label rows again. Measured on the
    /// founder's store (134k messages, the categorized Inbox), one ranked page, warm: Inbox 213 ms to
    /// 4 ms, Sent 118 ms to 51 ms, All Mail unchanged (its cost is the aggregate, GRE-529), the same
    /// pairs in all three.
    static func scopedSelection(_ rawSel: String, arguments: StatementArguments,
                                accounts: Set<String>) -> (sql: String, arguments: StatementArguments) {
        let scope = Self.accountScope(accounts, column: "+accountId")
        return ("SELECT DISTINCT accountId, threadId FROM (\(rawSel)) WHERE \(scope.clause)",
                arguments + StatementArguments(scope.arguments))
    }

    func summariesViaSQL(threadIDsSQL rawSel: String, arguments: StatementArguments, accounts: Set<String>,
                         showingTrash: Bool? = false, limit: Int? = nil) async throws -> [ThreadSummary] {
        try await dbWriter.read { db in
            try Self.summariesViaSQL(db, threadIDsSQL: rawSel, arguments: arguments, accounts: accounts,
                                     showingTrash: showingTrash, limit: limit)
        }
    }

    /// The same, inside a read the caller already holds, so a caller that chooses its threads first
    /// (`threadSummariesAllMail`, GRE-529) describes them from the same snapshot it chose them in.
    static func summariesViaSQL(_ db: Database, threadIDsSQL rawSel: String, arguments: StatementArguments,
                                accounts: Set<String>, showingTrash: Bool? = false,
                                limit: Int? = nil) throws -> [ThreadSummary] {
        // Applied to all four queries, so every field describes the same set of messages the
        // conversation will show (GRE-484).
        let visibleBare = Self.visibleMessages(showingTrash: showingTrash, messageID: "message.id",
                                               accountID: "message.accountId")
        let visibleM = Self.visibleMessages(showingTrash: showingTrash, messageID: "m.id", accountID: "m.accountId")
        let scoped = Self.scopedSelection(rawSel, arguments: arguments, accounts: accounts)
        let scopedSel = scoped.sql
        let scopedArgs = scoped.arguments

        // How every query below reaches a selected thread's messages: the selected pairs drive a
        // `CROSS JOIN` into `message`, which SQLite documents as fixing the join order, so each
        // pair is an index probe on `message_on_account_threadId (accountId, threadId)`.
        //
        // **Measured, not reasoned, on the 200,000-message fixture.** The obvious spelling,
        // `WHERE (accountId, threadId) IN (<pairs>)`, is correct and 3x slower: with no
        // `sqlite_stat1` the planner uses only the LEADING column of the row value, walks
        // `message_on_accountId` over the whole account and filters each message through a bloom
        // filter (Inbox limit 200: 0.76s before this slice, 2.33s with the row-value IN). The
        // bare-`threadId` IN it replaced was fast because `message_on_threadId` is selective;
        // the join restores that selectivity on the pair. `alias` names `message` in the query.
        // Q2 and Q3 join `message_label` with a CROSS JOIN too, for the same reason: as a plain
        // JOIN the planner put it BEFORE `message` and read every label row of the account per
        // selected thread (Q2 alone: 5.3s for 200 threads, 0.2s cross-joined).
        func messagesOf(_ pairs: String, as alias: String = "message") -> String {
            """
            (\(pairs)) AS sel CROSS JOIN message\(alias == "message" ? "" : " \(alias)")
                ON \(alias).accountId = sel.accountId AND \(alias).threadId = sel.threadId
            """
        }

        // NULL `latest` sorts last under DESC in SQLite, which is what the Swift sort does too by
        // mapping nil to `.distantPast`. The tiebreak is `threadId ASC`, matching `$0.id < $1.id`.
        let ranked: String
        if let n = limit {
            ranked = """
                SELECT accountId, threadId FROM (
                    SELECT message.accountId AS accountId, message.threadId AS threadId,
                           MAX(message.internalDate) AS latest
                    FROM \(messagesOf(scopedSel))
                    WHERE 1\(visibleBare)
                    GROUP BY message.accountId, message.threadId
                    ORDER BY latest DESC, threadId ASC, accountId ASC LIMIT \(max(0, n))
                )
                """
        } else {
            ranked = scopedSel
        }

        // The selection is evaluated ONCE, here, and handed to Q1 to Q4 as one JSON array of
        // `[accountId, threadId]` pairs read back through `json_each`. Spliced in as a subquery
        // instead, each of the four re-ran it: harmless while it was a bare-`threadId` IN list,
        // but with the pair join it cost All Mail (limit 200) 1.77s against 1.14s before this
        // slice, measured on the 200,000-message fixture. One JSON parameter rather than one `?`
        // per value, because an unlimited All Mail selects 50,000 pairs, past SQLite's bound
        // variable limit. An empty selection has nothing to describe.
        //
        // **SQLite builds the JSON itself (`json_group_array`), not Swift.** The first cut fetched
        // every pair into a GRDB `Row` and ran `JSONEncoder` over them, which is invisible at 200
        // pairs and is most of what made UNLIMITED All Mail (50,000 pairs) slower than before this
        // slice. When this was written every list the app showed was unlimited; since 2026-09-28
        // `MailListModel` pages 300 rows at a time and passes a `limit` on every route, so the
        // limited path is the one the app pays and the unlimited one is only a worst case now.
        // The unlimited measurement is kept as that worst case. Measured on the 200,000-message fixture, same
        // session, three runs each, All Mail unlimited: pre-slice 2.61 / 2.44 / 3.28s, Swift-side
        // encoding 2.74 / 2.80 / 2.92s, this 2.61 / 2.63 / 2.65s. The limited paths are unchanged.
        //
        // **Do not splice `scopedSel` back in for the unlimited case** (it is tempting: with no
        // limit `ranked` IS `scopedSel`, so the round trip looks pointless). Measured: each of the
        // four queries then re-runs the selection (0.2s for All Mail alone), and All Mail went to
        // 3.09 / 3.22s, the Inbox 0.45 -> 0.91s, and the split Inbox 0.59 -> 1.38s.
        let pairsJSON = try String.fetchOne(db, sql: """
            SELECT json_group_array(json_array(accountId, threadId)) FROM (\(ranked))
            """, arguments: scopedArgs) ?? "[]"
        guard pairsJSON != "[]" else { return [] }
        let sel = """
            SELECT json_extract(value, '$[0]') AS accountId, json_extract(value, '$[1]') AS threadId
            FROM json_each(?)
            """
        let selArguments: StatementArguments = [pairsJSON]

        // Q1: one row per (account, thread): messageCount, latestDate, oldest subject, newest
        // snippet. NULL internalDate sorts first in ASC (= oldest, matching summarize's
        // nil->distantPast) and last in DESC (= never newest unless all-nil); `id` breaks ties.
        // FIRST_VALUE's default frame starts at UNBOUNDED PRECEDING, so it returns the partition's
        // first row per the ordering. `SELECT DISTINCT` over the partition key AND every window
        // output collapses each account/thread pair's messages to its one summary row, same as
        // the bare `threadId` version did before accounts existed.
        let q1 = try Row.fetchAll(db, sql: """
            SELECT DISTINCT message.accountId AS accountId, message.threadId AS threadId,
                COUNT(*) OVER (PARTITION BY message.accountId, message.threadId) AS cnt,
                MAX(internalDate) OVER (PARTITION BY message.accountId, message.threadId) AS latestDate,
                FIRST_VALUE(subject) OVER (PARTITION BY message.accountId, message.threadId ORDER BY internalDate ASC, id ASC) AS oldestSubject,
                FIRST_VALUE(snippet) OVER (PARTITION BY message.accountId, message.threadId ORDER BY internalDate DESC, id DESC) AS newestSnippet,
                MAX(hasAttachments) OVER (PARTITION BY message.accountId, message.threadId) AS anyAttachment
            FROM \(messagesOf(sel))
            WHERE 1\(visibleBare)
            """, arguments: selArguments)

        // Q2 — per-thread message counts for the two labels the summary counts rather than merely
        // reports: UNREAD (the badge) and DRAFT (one list marker per draft, GRE-475). The
        // message_label PK makes at most one row per (account, message, label), so COUNT(*) counts
        // messages. One query for both, grouped by label, rather than a second copy of this shape.
        //
        // The join carries `ml.accountId = m.accountId`, not merely `ml.messageId = m.id`: two
        // accounts can share a bare message id, and message_label rows are per-account, so without
        // that second condition a label on the OTHER account's colliding message would be counted
        // here too.
        //
        // A TRASHED draft does not count. Gmail keeps BOTH labels on one (`["DRAFT", "TRASH"]`,
        // probed live for GRE-476), and `ReadingPaneModel.shown` hides trashed messages outside the
        // Trash mailbox, so counting them would put a Draft marker on a row whose conversation
        // contains no draft. The founder's own mailbox has exactly that thread. The marker is
        // therefore absent on a thread row in Trash, which is a deliberate simplification rather
        // than the inverse defect: nothing there claims a draft that is not shown, and in message
        // mode the trashed draft is its own row and does carry the marker.
        //
        // Unread is NOT filtered the same way, on purpose: that would change a badge count that
        // predates this work and is not what this issue is about. It is the same latent
        // inconsistency (every other field here — messageCount, participants, snippet, latestDate —
        // also aggregates over trashed messages), recorded rather than silently widened.
        var unreadByThread: [String: Int] = [:], draftsByThread: [String: Int] = [:]
        for r in try Row.fetchAll(db, sql: """
            SELECT m.accountId AS accountId, m.threadId AS threadId, ml.labelId AS labelId, COUNT(*) AS n
            FROM \(messagesOf(sel, as: "m"))
            CROSS JOIN message_label ml ON ml.messageId = m.id AND ml.accountId = m.accountId
            WHERE ml.labelId IN ('UNREAD', 'DRAFT')\(visibleM)
            GROUP BY m.accountId, m.threadId, ml.labelId
            """, arguments: selArguments) {
            let a: String = r["accountId"], t: String = r["threadId"], l: String = r["labelId"]; let n: Int = r["n"]
            let key = Self.accountScopedKey(a, t)
            if l == "UNREAD" { unreadByThread[key] = n } else { draftsByThread[key] = n }
        }

        // Q3: distinct labels per (account, thread) (union across the thread's messages), sorted
        // in Swift. Same account-matched join as Q2, for the same reason.
        var labelsByThread: [String: [String]] = [:]
        for r in try Row.fetchAll(db, sql: """
            SELECT DISTINCT m.accountId AS accountId, m.threadId AS threadId, ml.labelId AS labelId
            FROM \(messagesOf(sel, as: "m"))
            CROSS JOIN message_label ml ON ml.messageId = m.id AND ml.accountId = m.accountId
            WHERE 1\(visibleM)
            """, arguments: selArguments) {
            let a: String = r["accountId"], t: String = r["threadId"]; let l: String = r["labelId"]
            labelsByThread[Self.accountScopedKey(a, t), default: []].append(l)
        }

        // Q4: each distinct sender once per (account, thread), in first-appearance order (rn=1 =
        // the sender's earliest message; outer ORDER BY sorts senders by that first message).
        // Non-null senders only.
        var participantsByThread: [String: [String]] = [:]
        for r in try Row.fetchAll(db, sql: """
            SELECT accountId, threadId, sender FROM (
                SELECT message.accountId AS accountId, message.threadId AS threadId, sender, internalDate, id,
                       ROW_NUMBER() OVER (PARTITION BY message.accountId, message.threadId, sender ORDER BY internalDate ASC, id ASC) AS rn
                FROM \(messagesOf(sel))
                WHERE sender IS NOT NULL\(visibleBare)
            ) WHERE rn = 1
            ORDER BY accountId, threadId, internalDate ASC, id ASC
            """, arguments: selArguments) {
            let a: String = r["accountId"], t: String = r["threadId"]; let se: String = r["sender"]
            participantsByThread[Self.accountScopedKey(a, t), default: []].append(se)
        }

        // Assemble one ThreadSummary per Q1 row, then order threads (latestDate desc, id asc) —
        // identical to summarize's final sort.
        var summaries: [ThreadSummary] = []
        summaries.reserveCapacity(q1.count)
        for r in q1 {
            let acct: String = r["accountId"]
            let tid: String = r["threadId"]
            let key = Self.accountScopedKey(acct, tid)
            let subject: String? = r["oldestSubject"]
            let latestDate: Date? = r["latestDate"]
            let snippet: String? = r["newestSnippet"]
            let cnt: Int = r["cnt"]
            let anyAtt: Int = r["anyAttachment"] ?? 0
            summaries.append(ThreadSummary(
                accountId: acct, id: tid, subject: subject, latestDate: latestDate, snippet: snippet,
                participants: participantsByThread[key] ?? [], unreadCount: unreadByThread[key] ?? 0,
                draftCount: draftsByThread[key] ?? 0,
                messageCount: cnt, labelIds: (labelsByThread[key] ?? []).sorted(),
                hasAttachments: anyAtt != 0))
        }
        return summaries.sorted {
            let l = $0.latestDate ?? .distantPast, r = $1.latestDate ?? .distantPast
            return l != r ? l > r : $0.id < $1.id
        }
    }

    /// Per-label unread badge counts: labelId -> number of distinct threads in that label
    /// with at least one unread message. The `UNREAD` pseudo-label itself is excluded.
    ///
    /// A TRASHED message counts for nothing, on either side of the question, except in the Trash
    /// itself (GRE-452). Without that a thread whose only unread message sat in the Trash still added
    /// one to a label's badge while the row it was counting drew as read: `summariesViaSQL` has
    /// excluded trashed messages from `unreadCount` since GRE-484 and this query had not caught up.
    /// That is GRE-484's own defect one level over, in the number rather than the row. Trash keeps
    /// them because Trash lists a thread BECAUSE a message is trashed, which is the same inversion
    /// `trashExclusion` and `visibleMessages` make everywhere else.
    ///
    /// Note what is deliberately NOT changed. GRE-452 proposed requiring the label and `UNREAD` on the
    /// SAME message, as `unreadMessageCounts` does. That would be wrong here, because it would make
    /// the badge disagree with the list it labels: a thread joins a label mailbox when ANY visible
    /// message carries the label, and its row draws unread when ANY visible message is unread, with no
    /// requirement that those be the same message. Same-message is right for the unthreaded badge
    /// because there each row IS a message. Checked against the founder's live store, where both rules
    /// return identical counts today, so the data could not settle it and the reasoning had to.
    /// The SQL itself, lifted out of the function so `QueryPlanTests` can EXPLAIN the REAL query
    /// rather than a re-typed copy of it. A test that asserts against its own copy of a query passes
    /// for ever after the original changes, which is the shape this repo has shipped before.
    ///
    /// A function of the scope now, not a fixed string (GRE-205): every JOIN against `message_label`
    /// gained `AND ... .accountId = ... .accountId`, because a bare `messageId` match can pair a
    /// message with a label row from a DIFFERENT account that happens to share its id (composite keys
    /// allow the collision). Without that, an account with NO unread mail of its own could inherit
    /// "unread" from another account's message sharing its id, the exact shape
    /// `ScopedListTests.testUnreadCountsFollowTheScope` was written to catch. Each CTE and the outer
    /// query are ALSO restricted to the scope directly: an unscoped CTE lets another account's unread
    /// message mark this account's thread unread, which the account-matched join alone would not stop
    /// (a thread id string is exactly as shareable as a message id).
    /// **Fix round 1 (review Important).** The CTEs used to key on bare `threadId`, scoped only by
    /// their own WHERE clause. That excludes accounts OUTSIDE the scope correctly, but says nothing
    /// once two accounts sharing a colliding thread id are BOTH in scope at once, which is the
    /// unified case and the DEFAULT: an unread message on account B's copy wrote the bare string
    /// into `unread_live`, and the outer query's `m.threadId IN (SELECT threadId FROM unread_live)`
    /// then marked account A's differently-owned same-named thread unread too, over-counting the
    /// badge silently. `unreadMessageCounts` never had this gap, because its join matches `accountId`
    /// directly with no bare-string intermediate; this now does the same thing `summariesViaSQL`'s Q1
    /// already does, keying and matching on the PAIR rather than the string.
    ///
    /// `testAnUnreadMessageInOneAccountDoesNotMarkAnotherAccountsSameNamedThreadUnread` is the test
    /// that can see it: single-account tests cannot, because a single-account scope has no OTHER
    /// account inside it to leak from, exactly as a migrated-account-only fixture cannot see a
    /// scoping bug (this plan's own global constraint, one level up).
    ///
    /// The final `COUNT(DISTINCT ...)` is ALSO keyed on the pair now, not the bare `threadId`, for
    /// the mirror reason: two DIFFERENT accounts genuinely both holding an unread thread that happens
    /// to share an id would otherwise undercount to one. Not the defect this round's test targets,
    /// but the same class, two lines away, and free to close while the CTEs are already being
    /// rewritten to carry `accountId`. `char(1)` (a control character) separates the two halves,
    /// matching `accountScopedKey`'s own choice, since neither an account id nor a Gmail id should
    /// ever contain one.
    ///
    /// **Counted outward from the unread threads (store audit F2, 2026-10-15).** The query used to start
    /// from EVERY label row of the scope (`message_label_on_labelId (accountId=?)`, 354k rows on a
    /// 200k-message store at real label density) and test each against the two thread sets: about
    /// 0.9 s per account, paid on every sidebar reload. Both sets are now built from the `UNREAD`
    /// label rows alone (`unreadLiveCTE`), and the outer query walks only the threads in `unread_any`
    /// (a superset of `unread_live`), their messages by `message_on_account_threadId` and those
    /// messages' labels by the primary key. The work scales with the threads that hold unread mail,
    /// not with the mailbox: on the 200k realistic harness (release, 4% of mail unread) about 0.96 s
    /// became about 76 ms per account. **The gain depends on the unread share, and it reverses when
    /// most mail is unread.** Measured on 100k (review, 2026-10-15): no unread 239 ms to 0 ms, 4%
    /// 289 to 50 ms, a third 351 to 342 ms, but everything unread 415 to 531 ms (4 per thread) and
    /// 841 to 918 ms (1 per thread, 6 labels), about +28% at worst. The reason: this shape seeds
    /// from the UNREAD rows and then makes RANDOM primary-key lookups into `message` and
    /// `message_label` per unread message, where the old shape read the account's label rows in one
    /// SEQUENTIAL index walk. When nearly every thread is unread, the seeded walk visits as many
    /// rows as the old one did, and each visit costs more.
    /// `CROSS JOIN` pins that order: without `sqlite_stat1` the planner is free
    /// to drive from `message_label` again, which is the plan this replaced. The rule itself is
    /// unchanged, pinned by `UnreadThreadCountsParityTests` (an independent Swift oracle over two
    /// colliding accounts) and the 200k harness's printed counts; the plan by `IndexPlanTests`.
    static func unreadThreadCountsSQL(accounts: Set<String>) -> (sql: String, arguments: [String]) {
        let uScope = accountScope(accounts, column: "u.accountId")
        let sql = """
                WITH \(unreadLiveCTE(uScope: uScope.clause)),
                unread_any AS (
                    SELECT DISTINCT u.accountId AS accountId, m2.threadId AS threadId
                    FROM message_label u INDEXED BY message_label_on_labelId
                    CROSS JOIN message m2 ON m2.accountId = u.accountId AND m2.id = u.messageId
                    WHERE \(uScope.clause) AND u.labelId = 'UNREAD'
                )
                SELECT ml.labelId AS labelId, COUNT(DISTINCT m.accountId || char(1) || m.threadId) AS cnt
                FROM unread_any ua
                CROSS JOIN message m ON m.accountId = ua.accountId AND m.threadId = ua.threadId
                CROSS JOIN message_label ml ON ml.accountId = m.accountId AND ml.messageId = m.id
                WHERE ml.labelId <> 'UNREAD'
                  AND (ml.labelId = 'TRASH'
                       OR (NOT EXISTS (SELECT 1 FROM message_label t
                                       WHERE t.accountId = m.accountId AND t.messageId = m.id AND t.labelId = 'TRASH')
                           AND (m.accountId, m.threadId) IN (SELECT accountId, threadId FROM unread_live)))
                GROUP BY ml.labelId
        """
        // `uScope` appears twice (both CTEs), so its arguments are bound twice, in the SAME order
        // the `?` marks appear in the text above. The outer query needs no scope of its own: every
        // row it reaches is joined, on `accountId`, from a pair `unread_any` already scoped.
        return (sql, uScope.arguments + uScope.arguments)
    }

    /// The thread-unread rule, with ONE owner (GRE-384): `(accountId, threadId)` pairs holding an
    /// UNREAD message that is not trashed. `unreadThreadCountsSQL` and `unreadInboxThreadCount` both
    /// splice this in, so a change to the rule (it has changed twice, GRE-182 and GRE-205) is made
    /// once. Keyed on the PAIR, never the bare thread id; see `unreadThreadCountsSQL` for why.
    /// `uScope` is an `accountScope(_:column: "u.accountId")` clause; the caller binds its arguments.
    ///
    /// Driven from the `UNREAD` label rows (`message_label_on_labelId (accountId=? AND labelId=?)`),
    /// not from the account's messages (store audit F2): it used to walk every message of the scope
    /// by `message_on_account_threadId (accountId=?)` to find the few that are unread. The scope is
    /// on `u` for the same reason: a scope on `m2` alone leaves `u` with no leading `accountId` to seek.
    /// `INDEXED BY` because, with no `sqlite_stat1`, the planner prefers the COVERING primary key on
    /// `accountId` alone, which reads every label row of the account to find the UNREAD ones (the
    /// `addressBook` query met the same choice). It also makes a dropped index an error rather than a
    /// silent full walk.
    static func unreadLiveCTE(uScope: String) -> String {
        """
        unread_live AS (
                    SELECT DISTINCT u.accountId AS accountId, m2.threadId AS threadId
                    FROM message_label u INDEXED BY message_label_on_labelId
                    CROSS JOIN message m2 ON m2.accountId = u.accountId AND m2.id = u.messageId
                    WHERE \(uScope) AND u.labelId = 'UNREAD'
                      AND NOT EXISTS (SELECT 1 FROM message_label t2
                                      WHERE t2.accountId = u.accountId AND t2.messageId = u.messageId AND t2.labelId = 'TRASH')
                )
        """
    }

    /// `accounts` has no default (GRE-205): see `unreadThreadCountsSQL` for what a default hid before.
    public func unreadThreadCounts(accounts: Set<String>) async throws -> [String: Int] {
        try await dbWriter.read { db in
            // The two thread sets are computed ONCE each, as uncorrelated CTEs. This is not a
            // stylistic change (GRE-182).
            //
            // The previous shape put `ml.labelId = 'TRASH' OR ...` INSIDE the `m.threadId IN (...)`
            // subquery, which correlated that subquery to the outer row's label. SQLite then cannot
            // materialise it: it re-runs the whole "which threads hold an unread message" scan for
            // EVERY outer row. The perf harness measured the cost on 200,000 messages at
            // **1,091 seconds** — eighteen minutes, for a query the sidebar runs on every sync. It is
            // imperceptible on a small mailbox, which is why it survived: the founder's own store has
            // about 300 threads.
            //
            // Split in two because the Trash mailbox genuinely asks a different question. Everywhere
            // else a trashed message must not make its thread unread; in Trash it is the only thing
            // that can. Two uncorrelated sets say that plainly and let each be built once.
            let (sql, args) = Self.unreadThreadCountsSQL(accounts: accounts)
            let rows = try Row.fetchAll(db, sql: sql, arguments: StatementArguments(args))
            var result: [String: Int] = [:]
            for row in rows {
                let id: String = row["labelId"]
                result[id] = row["cnt"]
            }
            return result
        }
    }

    /// Per-label unread badge counts with threading off (GRE-448 §8.2): labelId -> the number of
    /// messages carrying both that label and `UNREAD`, on the SAME message. `UNREAD` itself is excluded.
    ///
    /// Same-message IS right here, unlike the threaded version above, because each row is one message.
    /// Trashed messages are excluded for the same reason as there, and with the same exception:
    /// `messageSummaries(inLabel:)` does not list a trashed message outside the Trash, so counting one
    /// badges a row the list will not show (GRE-452).
    ///
    /// `accounts` has no default (GRE-205). The join to `u` and the trash check both gained
    /// `.accountId = ml.accountId`, for the same reason `unreadThreadCountsSQL` did: a bare
    /// `messageId` match does not know which account's label row it just paired with.
    /// How many drafts the accounts hold, for the sidebar's Drafts number (GRE-537): every draft, not
    /// unread ones, as Gmail shows it. A TRASHED draft does not count: Gmail keeps both labels on one.
    public func draftCount(accounts: Set<String>) async throws -> Int {
        guard !accounts.isEmpty else { return 0 }
        let (sql, args) = Self.draftCountSQL(accounts: accounts)
        return try await dbWriter.read { db in
            try Int.fetchOne(db, sql: sql, arguments: StatementArguments(args)) ?? 0
        }
    }

    /// The statement `draftCount` runs, so `DraftCountTests` plans exactly it: an `(accountId, labelId)`
    /// index range per account, and the primary key for the TRASH check. `INDEXED BY` because, with no
    /// `sqlite_stat1`, the planner took the primary key on its `accountId` prefix alone, walking every
    /// label row of the account to find the drafts (planned 2026-11-02; `addressBook` met the same).
    static func draftCountSQL(accounts: Set<String>) -> (sql: String, arguments: [String]) {
        let scope = accountScope(accounts, column: "ml.accountId")
        return ("""
            SELECT COUNT(*) FROM message_label ml INDEXED BY message_label_on_labelId
            WHERE \(scope.clause) AND ml.labelId = 'DRAFT'
              AND NOT EXISTS (SELECT 1 FROM message_label t
                              WHERE t.accountId = ml.accountId AND t.messageId = ml.messageId AND t.labelId = 'TRASH')
            """, scope.arguments)
    }

    public func unreadMessageCounts(accounts: Set<String>) async throws -> [String: Int] {
        try await dbWriter.read { db in
            let scope = Self.accountScope(accounts, column: "ml.accountId")
            let rows = try Row.fetchAll(db, sql: """
                SELECT ml.labelId AS labelId, COUNT(*) AS cnt
                FROM message_label ml
                JOIN message_label u ON u.messageId = ml.messageId AND u.accountId = ml.accountId AND u.labelId = 'UNREAD'
                WHERE \(scope.clause)
                  AND ml.labelId <> 'UNREAD'
                  AND (ml.labelId = 'TRASH' OR NOT EXISTS (
                        SELECT 1 FROM message_label t
                        WHERE t.messageId = ml.messageId AND t.accountId = ml.accountId AND t.labelId = 'TRASH'))
                GROUP BY ml.labelId
                """, arguments: StatementArguments(scope.arguments))
            var result: [String: Int] = [:]
            for row in rows {
                let id: String = row["labelId"]
                result[id] = row["cnt"]
            }
            return result
        }
    }

    /// Message ids within a thread that carry `labelID`. The one query behind the conversation view's
    /// unread dots, per-message stars and Sent chips (GRE-447). It replaced two copies of this SQL that
    /// differed only in the label literal; a Sent chip would have been a third.
    /// Account-scoped (GRE-205 Task 8: the bare, unqualified form is gone). The join carries
    /// `ml.accountId = m.accountId`, and the thread lookup itself is narrowed to `accountId`, so a
    /// second account's same-named thread or a colliding message id cannot contribute to the answer.
    public func messageIDs(inThread threadID: String, accountId: String, withLabel labelID: String) async throws -> Set<String> {
        try await dbWriter.read { db in
            let ids = try String.fetchAll(db, sql: """
                SELECT m.id FROM message m
                JOIN message_label ml ON ml.messageId = m.id AND ml.accountId = m.accountId
                WHERE m.threadId = ? AND m.accountId = ? AND ml.labelId = ?
                """, arguments: [threadID, accountId, labelID])
            return Set(ids)
        }
    }

    /// Account-scoped (GRE-205 Task 8: the bare, unqualified form is gone). Delegates to
    /// `messageIDs(inThread:accountId:withLabel:)`, so a second account's colliding thread cannot
    /// contribute an unread message id to the answer.
    public func unreadMessageIDs(inThread threadID: String, accountId: String) async throws -> Set<String> {
        try await messageIDs(inThread: threadID, accountId: accountId, withLabel: "UNREAD")
    }

    /// Account-scoped (GRE-205 Task 8: the bare, unqualified form is gone). Which messages in this
    /// thread are starred, for the per-message star in the conversation view. Gmail's `STARRED` is a
    /// per-MESSAGE label; the thread-level star in the list is the union of these, which
    /// `ThreadSummary.labelIds` already provides.
    public func starredMessageIDs(inThread threadID: String, accountId: String) async throws -> Set<String> {
        try await messageIDs(inThread: threadID, accountId: accountId, withLabel: "STARRED")
    }

    /// Account-scoped (GRE-205 Task 8: the bare, unqualified form is gone). Every label carried by any
    /// message in the thread, for the conversation header's chips (GRE-447). The join carries
    /// `ml.accountId = m.accountId`, and the thread lookup narrows to `accountId`, so a second
    /// account's colliding thread cannot contribute a label to the answer.
    ///
    /// Not `MailRow.chips`: GRE-391 deliberately hides the mailbox being viewed there, so an Inbox row
    /// never shows "Inbox", while the conversation header should.
    public func labelIDs(inThread threadID: String, accountId: String) async throws -> Set<String> {
        try await dbWriter.read { db in
            Set(try String.fetchAll(db, sql: Self.threadLabelIDsSQL, arguments: [threadID, accountId]))
        }
    }

    /// The statement behind `labelIDs(inThread:accountId:)`, lifted out so `IndexPlanTests` plans the
    /// string this executes rather than a copy of it.
    ///
    /// `CROSS JOIN` is what makes this fast, and it must stay (GRE-515). SQLite never reorders a
    /// CROSS JOIN, so the thread's own few messages are the outer loop and each one's labels come from
    /// the primary key. As a plain JOIN, with no `sqlite_stat1` to say otherwise, the planner started
    /// from `message_label_on_labelId` instead, because that index yields `DISTINCT labelId` pre-sorted,
    /// and walked every label row the account has: 140 ms median, 712 ms cold, on 134k messages, paid
    /// twice per conversation opened. `summariesViaSQL`'s label joins are CROSS JOINs for the same reason.
    static let threadLabelIDsSQL = """
        SELECT DISTINCT ml.labelId FROM message m
        CROSS JOIN message_label ml ON ml.messageId = m.id AND ml.accountId = m.accountId
        WHERE m.threadId = ? AND m.accountId = ?
        """

    /// Account-scoped (GRE-205 Task 8: the bare, unqualified form is gone). The labels on one message
    /// (GRE-448): the single-message pane's star, unread and Sent flags and its chips, where
    /// `labelIDs(inThread:accountId:)` would report the whole conversation's union. A second account's
    /// colliding message cannot contribute a label to the answer.
    public func labelIDs(forMessage messageID: String, accountId: String) async throws -> Set<String> {
        try await dbWriter.read { db in
            Set(try String.fetchAll(db, sql: "SELECT labelId FROM message_label WHERE messageId = ? AND accountId = ?",
                                    arguments: [messageID, accountId]))
        }
    }

    static func summarize(messages: [Message], labels: [MessageLabel]) -> [ThreadSummary] {
        // Keyed on `(accountId, id)` pairs, as the SQL path is: a bare message or thread id can exist
        // in two accounts, and grouping on it merges two accounts' mail into one summary.
        let labelsByMsg = Dictionary(grouping: labels, by: { accountScopedKey($0.accountId, $0.messageId) })
        let byThread = Dictionary(grouping: messages, by: { accountScopedKey($0.accountId, $0.threadId) })
        let summaries: [ThreadSummary] = byThread.map { _, msgs in
            let threadId = msgs[0].threadId
            let accountId = msgs[0].accountId
            // (date, id) ascending. The id tiebreak makes oldest/newest deterministic when internalDate
            // is equal or NULL (a bare date sort leaves ties in nondeterministic fetch order); the SQL
            // aggregation path mirrors this exact ordering (see summariesViaSQL).
            let sorted = msgs.sorted {
                let l = $0.internalDate ?? .distantPast, r = $1.internalDate ?? .distantPast
                return l != r ? l < r : $0.id < $1.id
            }
            let newest = sorted.last
            let oldest = sorted.first
            var seen = Set<String>(), participants: [String] = []
            for s in sorted.compactMap(\.sender) where seen.insert(s).inserted { participants.append(s) }
            let labelIDs = Set(msgs.flatMap { labelsByMsg[accountScopedKey($0.accountId, $0.id)]?.map(\.labelId) ?? [] })
            let unread = msgs.filter { (labelsByMsg[accountScopedKey($0.accountId, $0.id)]?.contains { $0.labelId == "UNREAD" }) == true }.count
            let drafts = msgs.filter { (labelsByMsg[accountScopedKey($0.accountId, $0.id)]?.contains { $0.labelId == "DRAFT" }) == true }.count
            return ThreadSummary(accountId: accountId, id: threadId, subject: oldest?.subject, latestDate: newest?.internalDate,
                                 snippet: newest?.snippet, participants: participants, unreadCount: unread,
                                 draftCount: drafts,
                                 messageCount: msgs.count, labelIds: labelIDs.sorted(),
                                 hasAttachments: msgs.contains { $0.hasAttachments })
        }
        // latestDate descending; id ascending breaks ties so threads with equal latestDate order
        // deterministically (the SQL path applies the identical final ordering).
        return summaries.sorted {
            let l = $0.latestDate ?? .distantPast, r = $1.latestDate ?? .distantPast
            return l != r ? l > r : $0.id < $1.id
        }
    }

    /// Local full-text search over subject/sender/snippet.
    ///
    /// Every token is matched as a PREFIX (`linea*` finds "linear"). `FTS5Pattern(matchingAllTokensIn:)`
    /// matches whole tokens only, which makes live-as-you-type look broken: every keystroke before the
    /// last character of a word is a prefix, so the field found nothing until you typed a word exactly
    /// (founder-reported, 2026-09-09).
    ///
    /// The pattern is built from tokens stripped to alphanumerics, so raw user input cannot inject FTS5
    /// syntax (quotes, `NEAR`, `^`, parens, a bare `*`) — that would throw and take the whole search
    /// down rather than returning nothing.
    /// Local FTS5 search, newest first. `limit` caps the matches; `nil` means uncapped.
    ///
    /// In practice nothing production passes `nil`: `Search.run` defaults `limit` to 200 and hands it
    /// straight down, so the app AND the `FarnsworthSyncLive` CLI (which calls `run(query)` with no
    /// argument) are both capped at 200 where they used to be unbounded. An earlier version of this
    /// comment claimed the CLI and the coordinator passed no limit, which was never true after the cap
    /// landed. The uncapped path survives for direct callers and is pinned only by a test.
    ///
    /// Only the FINAL token gets a `*` wildcard. Prefixing every token is what made a short query
    /// explode: typing "a" became `"a"*` and matched the entire index (the reviewer measured 128,766
    /// matches on a synthetic 200k mailbox). Earlier tokens are words the user has finished typing, so
    /// they must match whole — the same bargain Gmail and Spotlight make.
    /// Local full-text search, now honouring Gmail's operators (GRE-202).
    ///
    /// The free text goes to FTS and every operator becomes a SQL predicate, ANDed together the way
    /// Gmail ANDs them. A query of nothing but operators (`is:unread has:attachment`) skips the FTS
    /// join entirely rather than matching nothing, which is what it used to do.
    ///
    /// The search CAP still applies after the ordering, so a capped search keeps the newest matches.
    ///
    /// `accounts` has no default (GRE-205). Before this, a search scoped to one account in the sidebar
    /// still matched every account's mail: the LIMIT applied to the union across every account, so a
    /// chatty first account could fill the cap and leave the scoped account looking as though it had
    /// almost nothing to find, with nothing saying so. Scoping at the SQL level, before the LIMIT, is
    /// what fixes that; scoping only the rows AFTER they come back (as the row-building layer already
    /// does) is too late to change which rows the LIMIT kept.
    public func searchLocal(_ query: String, accounts: Set<String>, limit: Int? = nil) async throws -> [Message] {
        let parsed = SearchQuery.parse(query)
        guard !parsed.isEmpty else { return [] }

        var clauses: [String] = []
        var args: [DatabaseValueConvertible] = []

        if parsed.hasFreeText {
            guard let match = Self.ftsMatch(parsed) else { return [] }
            clauses.append("message.rowid IN (SELECT rowid FROM message_ft WHERE message_ft MATCH ?)")
            args.append(match)
        }
        // LIKE with the value escaped and an explicit ESCAPE clause: a `%` or `_` typed into
        // `from:` is a character the user means literally, not a wildcard they did not ask for.
        for value in parsed.from {
            clauses.append("message.sender LIKE ? ESCAPE '\\'")
            args.append(Self.contains(value))
        }
        for value in parsed.to {
            clauses.append("message.toRecipients LIKE ? ESCAPE '\\'")
            args.append(Self.contains(value))
        }
        for value in parsed.subject {
            clauses.append("message.subject LIKE ? ESCAPE '\\'")
            args.append(Self.contains(value))
        }
        // By NAME, because that is what the user typed and ids are not something anyone knows —
        // case-insensitive, matching Gmail, which finds `label:mercury` for a label called Mercury.
        //
        // Also by ID, for two reasons. Gmail's own syntax is `in:inbox`, and the system labels are
        // stored under ids like `INBOX` whose display names are not always what a user would type.
        // And the search SCOPE builds its predicate from the sidebar item's id, so scoping to a
        // mailbox and typing its name are the same query.
        // Every EXISTS/NOT EXISTS below against `message_label` also ties `accountId = message.accountId`
        // (GRE-205 fix wave I4), not merely `messageId = message.id`. Two accounts can share a bare
        // message id, and `message_label` rows are per-account, so without that second condition a
        // label on the OTHER account's colliding message would match here too -- exactly the join
        // `summariesViaSQL`'s Q2/Q3 already carries, for the identical reason.
        for name in parsed.labels {
            clauses.append("""
                EXISTS (SELECT 1 FROM message_label ml
                        JOIN label l ON l.id = ml.labelId AND l.accountId = ml.accountId
                        WHERE ml.messageId = message.id AND ml.accountId = message.accountId
                          AND (l.name = ? COLLATE NOCASE OR l.id = ? COLLATE NOCASE))
                """)
            args.append(name)
            args.append(name)
        }
        if parsed.hasAttachment { clauses.append("message.hasAttachments = 1") }
        for (on, label) in [(parsed.isUnread, "UNREAD"), (parsed.isStarred, "STARRED"),
                            (parsed.isImportant, "IMPORTANT")] where on {
            clauses.append("""
                EXISTS (SELECT 1 FROM message_label
                        WHERE messageId = message.id AND accountId = message.accountId AND labelId = '\(label)')
                """)
        }
        // `is:read` is the absence of UNREAD, not a label of its own.
        if parsed.isRead {
            clauses.append("""
                NOT EXISTS (SELECT 1 FROM message_label
                            WHERE messageId = message.id AND accountId = message.accountId
                              AND labelId = 'UNREAD')
                """)
        }
        // Checked before the scope is added: a query that resolved to no real predicate returns []
        // regardless of scope, matching the pre-GRE-205 behaviour for that edge (an all-operator query
        // this store cannot answer, e.g. a bare `-word` exclusion with nothing else).
        guard !clauses.isEmpty else { return [] }

        // ANDed in last (Task 4's helper). An EMPTY `accounts` yields the literal `0`, so a scope
        // naming no account (a stale scope after the last account it named was removed) matches
        // nothing rather than silently widening to every account's mail.
        let scope = Self.accountScope(accounts, column: "message.accountId")
        clauses.append(scope.clause)
        for value in scope.arguments { args.append(value) }

        // Built before the closure: the SQL is a plain String and the bindings a `StatementArguments`,
        // both `Sendable`, whereas the `[any DatabaseValueConvertible]` they are assembled from is
        // not and cannot cross into a `@Sendable` read.
        let sql = """
            SELECT message.* FROM message
            WHERE \(clauses.joined(separator: "\n  AND "))
            ORDER BY message.internalDate DESC
            \(limit.map { "LIMIT \($0)" } ?? "")
            """
        // `StatementArguments(_:)` for an array of `DatabaseValueConvertible` is failable; it only
        // returns nil for a named-argument mismatch, which positional bindings cannot have.
        let bindings = StatementArguments(args) ?? StatementArguments()
        return try await dbWriter.read { db in
            try Message.fetchAll(db, sql: sql, arguments: bindings)
        }
    }

    /// `%value%`, with LIKE's own wildcards escaped.
    private static func contains(_ value: String) -> String {
        let escaped = value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "%", with: "\\%")
            .replacingOccurrences(of: "_", with: "\\_")
        return "%\(escaped)%"
    }

    /// The FTS5 expression for a query's free text.
    ///
    /// Words are stripped to alphanumerics, which removes every FTS5 meta character, and quoted so a
    /// term can sit next to the wildcard unambiguously.
    ///
    /// The trailing WILDCARD is the search-as-you-type affordance and it is withheld from a
    /// one-character final token. `"a"*` was measured at 128,766 matches on a synthetic 200k store —
    /// the first two characters of searching for any email address — and the rule lives here rather
    /// than in a caller so Enter and every other route get it too (GRE-389). It reasons about Latin
    /// script: `unicode61` makes a CJK ideograph its own token, so a one-character CJK query is a
    /// legitimate whole word this rule stops prefix-matching. A real difference, not an oversight.
    ///
    /// Returns nil when nothing survives sanitising, which means the user typed only punctuation.
    static func ftsMatch(_ q: SearchQuery) -> String? {
        var parts: [String] = []
        // Phrases first: a phrase is matched as a unit and never prefix-extended, because the user
        // quoting it is saying they know the whole of it.
        for phrase in q.phrases {
            let words = phrase.components(separatedBy: CharacterSet.alphanumerics.inverted)
                .filter { !$0.isEmpty }
            if !words.isEmpty { parts.append("\"\(words.joined(separator: " "))\"") }
        }
        let words = q.text
            .flatMap { $0.components(separatedBy: CharacterSet.alphanumerics.inverted) }
            .filter { !$0.isEmpty }
        for (i, word) in words.enumerated() {
            let isLast = i == words.count - 1 && q.phrases.isEmpty || i == words.count - 1
            parts.append(isLast && word.count >= 2 ? "\"\(word)\"*" : "\"\(word)\"")
        }
        guard !parts.isEmpty else { return nil }
        var match = parts.joined(separator: " ")
        let excluded = q.excluded
            .flatMap { $0.components(separatedBy: CharacterSet.alphanumerics.inverted) }
            .filter { !$0.isEmpty }
        if !excluded.isEmpty {
            match += " NOT (" + excluded.map { "\"\($0)\"" }.joined(separator: " OR ") + ")"
        }
        return match
    }
}

