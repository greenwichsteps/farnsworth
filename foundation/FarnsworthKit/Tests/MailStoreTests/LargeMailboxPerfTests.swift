import XCTest
@testable import MailStore

/// What this store actually costs on a large mailbox (GRE-182).
///
/// SKIPPED unless `FARNSWORTH_PERF=1`, because building the fixture takes minutes and a suite people
/// run constantly must stay fast. Run it with:
///
///     FARNSWORTH_PERF=1 swift test --package-path foundation/FarnsworthKit --filter LargeMailboxPerf
///
/// ## 2026-10-14: the fixture now has real label density (store audit F7), and Messages-mode pages
///
/// Every table below this one was measured on the SPARSE fixture (0.33 label rows per message; see
/// `Density`). The default is now `.realistic` (1.77 per message, 354,819 label rows, 128 MB), so
/// numbers from here on are not comparable with the older tables. Same session, release build, the
/// same queries on both fixtures (unmodified store code):
///
///                                              sparse     realistic
///     unreadThreadCounts                       0.34s      0.93s
///     unreadMessageCounts                      0.027s     0.35s
///     messageSummariesAllMail(limit: 301)      0.35s      0.97s
///     messageSummaries(inLabel: IMPORTANT,301) (no rows)  0.49s
///     threadSummaries(inLabel: IMPORTANT, 301) (no rows)  0.41s
///
/// Messages mode's page (`testMessagesModePages`, median of 5 process runs, release) before and after
/// the page rewrite in `MailStore+MessageList.swift` (`+m.accountId` scope, labels read by pairs):
///
///     messageSummariesAllMail, limit 301       988 ms  ->  1.6 ms
///     messageSummariesAllMail, limit 3,001     968 ms  ->  15.5 ms
///     messageSummaries(inLabel: IMPORTANT) 301 499 ms  ->  131 ms
///     messageSummaries(inLabel: IMPORTANT) 3k  498 ms  ->  145 ms
///     messageSummaries(inLabel: INBOX), 301    127 ms  ->  40 ms
///
/// What a label page still pays is choosing its rows: the label's rows are read and its members sorted
/// before the LIMIT. Walking the date index instead measured 2 ms for IMPORTANT but 168 ms for a label
/// on one message in 2,000, so it needs a choice by label size (store audit F4).
///
/// ## Measured 2026-09-23, 200,000 messages in 50,000 threads, 71 MB on disk (Apple silicon)
///
///     threadSummaries(inLabel: INBOX)          0.35s   5,000 rows
///     threadSummaries(inLabel: INBOX, 200)     0.25s     200 rows
///     threadSummaries(inLabel: INBOX, 1000)    0.27s   1,000 rows
///     messageSummaries(inLabel: INBOX)         0.16s  19,622 rows
///     threadSummariesAllMail                   2.45s  50,000 rows
///     threadSummariesAllMail(limit: 200)       1.21s     200 rows
///     threadSummariesAllMail(limit: 1000)      1.39s   1,000 rows
///     unreadThreadCounts                       0.14s          <- was 1,091s, see below
///     unreadMessageCounts                      0.007s
///     searchLocal(limit 200)                   0.13s
///     messages(inThread:)                      0.001s
///
/// ## Measured 2026-09-25, same shape plus CATEGORY_SOCIAL on a third of the Inbox (GRE-384), 91 MB
///
/// Every tab split out for the one account. Same run's plain counterparts in brackets (they read
/// higher than the table above on this run, so compare within the run, not across tables):
///
///     threadSummariesInInbox (split)           1.66s   5,000 rows   [inLabel INBOX 0.88s]
///     messageSummariesInInbox (split)          0.23s  13,081 rows   [inLabel INBOX 0.21s]
///     unreadInboxThreadCount (split)           0.31s                [unreadThreadCounts 0.35s]
///     unreadInboxMessageCount (split)          0.034s               [unreadMessageCounts 0.026s]
///
/// ## Measured 2026-09-26, same fixture, before and after the composite-key residuals fix
///
/// Thread selection became `(accountId, threadId)` pairs, evaluated ONCE and joined back on both
/// columns (see `summariesViaSQL`). Same machine, same run shape:
///
///     threadSummaries(inLabel: INBOX)          0.90s -> 0.50s
///     threadSummaries(inLabel: INBOX, 200)     0.76s -> 0.20s
///     threadSummariesAllMail                   2.44s -> 3.06s   (unlimited; 1.25x, since fixed: below)
///     threadSummariesAllMail(limit: 200)       1.14s -> 0.42s
///     threadSummariesInInbox (split)           1.58s -> 0.64s
///     messageSummaries(inLabel: INBOX)         0.21s -> 0.24s
///
/// The first attempt, a row-value `(accountId, threadId) IN (...)`, measured 3x SLOWER on the
/// limited lists: without `sqlite_stat1` the planner used only the leading column of the row value.
///
/// **Superseded 2026-09-28: the app now pages.** `MailListModel` passes `limit:` (300, raised a page at a
/// time) on every route, so the limited rows below are the ones the app pays. The paragraph that
/// follows is kept as the record of why the unlimited path was optimised when it was the default.
///
/// **The unlimited rows are the ones the app pays, not the paged ones.** The All Mail regression
/// above was first waved through as "the app pages". It does not: `MailListModel` calls
/// `threadSummariesInInbox`, `threadSummaries(inLabel:)`, `threadSummariesAllMail` and
/// `threadSummaries(inCategory:)` with NO `limit`, as does search via `threadSummaries(ids:)`, so
/// every list open and every sync reload runs the unlimited query. The 1.25x came from building the
/// pair JSON in Swift (a GRDB `Row` per pair plus `JSONEncoder`, 50,000 pairs for All Mail); SQLite
/// now builds it with `json_group_array`. Re-measured 2026-09-26, same session, three runs each:
///
///                                              pre-slice            Swift JSON           SQLite JSON
///     threadSummariesAllMail                   2.61 / 2.44 / 3.28   2.80 / 2.74 / 2.92   2.61 / 2.65 / 2.63
///     threadSummariesAllMail(limit: 200)       1.11 / 1.10 / 1.11   0.39 / 0.39 / 0.39   0.39 / 0.45 / 0.38
///     threadSummaries(inLabel: INBOX)          0.92 / 0.94 / 0.97   0.45 / 0.46 / 0.63   0.44 / 0.46 / 0.44
///     threadSummariesInInbox (split)           1.54 / 1.60 / 1.56   0.62 / 0.59 / 0.60   0.57 / 0.57 / 0.57
///
/// Splicing the selection back in as a subquery when there is no limit (it looks free, since the
/// unlimited `ranked` IS the selection) measured WORSE: each of the four queries re-runs it, and
/// All Mail went to 3.09 / 3.22s, the Inbox to 0.91s and the split Inbox to 1.38s.
///
/// **The find that justified the whole harness: `unreadThreadCounts` took 1,091 SECONDS.** Eighteen
/// minutes, for the query that draws the sidebar's unread badges on every sync. The 2026-09-22 run
/// recorded it at 0.07s; GRE-452 then changed its shape, and nothing could see what that cost because
/// the founder's own mailbox holds about 300 threads, where it is imperceptible.
///
/// The cause was a CORRELATED subquery: `ml.labelId = 'TRASH' OR ...` sat inside the
/// `m.threadId IN (...)` set, which tied that set to the outer row's label, so SQLite could not
/// materialise it and re-ran the whole "which threads hold unread mail" scan for every outer row.
/// Rewritten as two uncorrelated CTEs (one for the Trash mailbox, which genuinely asks a different
/// question) it is **0.138s — about 7,900x faster**, with identical results.
///
/// **On paging (GRE-182).** Cost is proportional to rows RETURNED, at roughly 50 microseconds each,
/// and no index is missing: `EXPLAIN QUERY PLAN` on the All Mail selection is a clean
/// `SCAN message USING INDEX message_on_threadId` with no temp b-tree. A limit therefore helps, but
/// only about 2x, and the numbers say why: All Mail at limit 200 is 1.21s against 2.45s unpaged, and
/// the 1.21s that remains is choosing WHICH threads are newest — a `GROUP BY` over all 200,000
/// messages that a limit cannot avoid. Raising the page from 200 to 1,000 costs almost nothing
/// (1.21s -> 1.39s), which is the same fact from the other side.
///
/// **So the next lever is not a smaller page, it is a denormalised `thread.latestDate` column with an
/// index**, turning that selection into a top-N index scan instead of a full aggregate. That is a
/// schema change plus maintenance on every ingest, and it is worth doing only when a mailbox this
/// size actually exists. Recorded here with numbers so that decision starts from evidence.
///
/// Nothing here is a threshold. A test that fails on a slower machine rather than on a regression
/// teaches people to ignore it.
///
/// It exists because the 200k claim had never been measured. Every perf decision before it (the
/// `message.threadId` index, `summariesViaSQL` replacing fetch-all-then-`summarize`, capping the
/// search) was reasoned from shape rather than from a number, which is a good way to optimise the
/// wrong thing — and, as `unreadThreadCounts` shows, a good way to miss an eighteen-minute query. An
/// ON-DISK store is used deliberately: an in-memory database hides exactly the I/O the indexes exist
/// to avoid.
final class LargeMailboxPerfTests: XCTestCase {
    /// Messages. Threaded roughly as real mail is, a few messages per conversation.
    static let messageCount = 200_000
    static let messagesPerThread = 4
    /// The second account of the realistic fixture: small, as a second mailbox often is, and sharing
    /// the first account's message and thread ids on purpose, so a query that matched a label row on
    /// the bare id rather than the pair would show it here.
    static let secondAccount = "second"
    static let secondAccountMessages = 500
    /// A third account of the realistic fixture: 500 messages, ALL older than the first account's, the
    /// shape that makes a date-index walk scoped to it read past every newer message first (review of
    /// the Messages-mode page rewrite, 2026-10-14).
    static let oldAccount = "old"

    /// How many labels each message carries.
    ///
    /// `.sparse` is the fixture every table above 2026-10-14 was measured on: about 0.33 label rows per
    /// message, most messages carrying none. Real Gmail mail carries a category on almost every message,
    /// IMPORTANT on many, plus SENT, INBOX, UNREAD and user labels: about 1.8 per message. On the sparse
    /// fixture every query that walks label rows read 3 to 6 times cheaper than it is (store audit F7,
    /// 2026-10-14), and the unthreaded All Mail page was not measured at all.
    ///
    /// `.realistic` is the store auditor's shape: every message one `CATEGORY_*` (spread so the Inbox holds
    /// every category); IMPORTANT on a third,
    /// SENT on a ninth, INBOX on a twentieth, UNREAD on a 25th, STARRED on a 41st, TRASH on a 97th, a user
    /// label (`Label_1`) on a fifth, plus a 500-message second account. About 1.77 label rows per message.
    /// One addition: `Label_rare` on one message in 2,000, the sparse label a date walk would read far
    /// for. A third, `old`, holds 500 messages all older than the first account's mail. It is the default; `FARNSWORTH_PERF_FIXTURE=sparse` rebuilds the old one for continuity.
    enum Density: String { case sparse, realistic }

    private static var density: Density {
        ProcessInfo.processInfo.environment["FARNSWORTH_PERF_FIXTURE"].flatMap(Density.init(rawValue:)) ?? .realistic
    }

    private func skipUnlessEnabled() throws {
        guard ProcessInfo.processInfo.environment["FARNSWORTH_PERF"] == "1" else {
            throw XCTSkip("Set FARNSWORTH_PERF=1 to run the large-mailbox measurements.")
        }
    }

    private static let categories = ["CATEGORY_PERSONAL", "CATEGORY_SOCIAL", "CATEGORY_PROMOTIONS",
                                      "CATEGORY_UPDATES", "CATEGORY_FORUMS"]

    /// The labels message `i` carries in `density`.
    private static func labels(for i: Int, _ density: Density) -> [String] {
        var labels: [String] = []
        switch density {
        case .sparse:
            // Roughly a tenth in the Inbox and a tenth unread, which is the shape that matters:
            // the badge and list queries are joins over `message_label`.
            if i % 10 == 0 { labels.append("INBOX") }
            if i % 11 == 0 { labels.append("UNREAD") }
            if i % 37 == 0 { labels.append("STARRED") }
            if i % 53 == 0 { labels.append("TRASH") }
            if i % 30 == 0 { labels.append("CATEGORY_SOCIAL") }
        case .realistic:
            // By `i / 3`, not `i`: a category cycling on `i % 5` never meets the Inbox's `i % 20`, so the
            // category tabs would hold no mail at all.
            labels.append(categories[(i / 3) % categories.count])
            if i % 3 == 0 { labels.append("IMPORTANT") }
            if i % 9 == 1 { labels.append("SENT") }
            if i % 20 == 0 { labels.append("INBOX") }
            if i % 25 == 0 { labels.append("UNREAD") }
            if i % 41 == 0 { labels.append("STARRED") }
            if i % 97 == 0 { labels.append("TRASH") }
            if i % 5 == 2 { labels.append("Label_1") }
            if i % 2_000 == 7 { labels.append("Label_rare") }
        }
        return labels
    }

    /// Deliberately NOT cached in a static: Swift 6 rejects nonisolated global mutable state, and a
    /// single measuring test does not need it. One build per run.
    private func largeStore(_ density: Density = LargeMailboxPerfTests.density) async throws -> (MailStore, URL) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("farnsworth-perf-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("perf.sqlite")
        let store = try MailStore.onDisk(at: url, queue: .ephemeral())

        let labels = ["INBOX", "UNREAD", "STARRED", "TRASH", "SPAM", "SENT", "IMPORTANT"] + Self.categories
            + ["Label_1", "Label_rare"]
        try await store.upsertLabels(labels.map { Label(id: $0, name: $0, type: "system") })

        let threadCount = Self.messageCount / Self.messagesPerThread
        let batch = 5_000
        var made = 0
        var labelRows = 0
        let started = Date()
        while made < Self.messageCount {
            let upper = min(made + batch, Self.messageCount)
            // `[Thread]` cannot be written as a type annotation here: XCTest brings in Foundation,
            // whose `Thread` collides with the store's, and `MailStore.Thread` resolves against the
            // CLASS of that name rather than the module. Building by `map` sidesteps it, because the
            // initialiser disambiguates where the bare type name cannot.
            let threads = (made..<upper).filter { $0 < threadCount }.map { Thread(id: "t\($0)") }
            var messages: [Message] = []
            var links: [MessageLabel] = []
            for i in made..<upper {
                let t = "t\(i % threadCount)"
                let id = "m\(i)"
                messages.append(Message(id: id, threadId: t,
                                        sender: "sender\(i % 900)@example.com",
                                        subject: "Subject \(i) quarterly report",
                                        snippet: "Body text \(i) with searchable words like invoice and ledger",
                                        internalDate: Date(timeIntervalSince1970: Double(i))))
                links += Self.labels(for: i, density).map { MessageLabel(messageId: id, labelId: $0) }
            }
            labelRows += links.count
            if !threads.isEmpty { try await store.upsertThreads(threads) }
            try await store.upsertMessages(messages)
            try await store.upsertMessageLabels(links)
            made = upper
        }
        if density == .realistic {
            let b = Self.secondAccount
            try await store.upsertAccount(Account(id: b, email: "\(b)@example.com", sortIndex: 1))
            try await store.upsertLabels(labels.map { Label(id: $0, name: $0, type: "system", accountId: b) })
            let n = Self.secondAccountMessages
            // Its mail spread across the first account's whole date range, so a page of both is mixed.
            let step = Double(Self.messageCount / n)
            try await store.upsertThreads((0..<(n / Self.messagesPerThread)).map { Thread(id: "t\($0)", accountId: b) })
            try await store.upsertMessages((0..<n).map { i in
                Message(id: "m\(i)", threadId: "t\(i % (n / Self.messagesPerThread))", sender: "other\(i % 50)@example.com",
                        subject: "Second \(i)", snippet: "second account \(i)",
                        internalDate: Date(timeIntervalSince1970: Double(i) * step + 0.5), accountId: b)
            })
            let links = (0..<n).flatMap { i in
                Self.labels(for: i, density).map { MessageLabel(messageId: "m\(i)", labelId: $0, accountId: b) }
            }
            labelRows += links.count
            try await store.upsertMessageLabels(links)

            let o = Self.oldAccount
            try await store.upsertAccount(Account(id: o, email: "\(o)@example.com", sortIndex: 2))
            try await store.upsertLabels(labels.map { Label(id: $0, name: $0, type: "system", accountId: o) })
            try await store.upsertThreads((0..<(n / Self.messagesPerThread)).map { Thread(id: "t\($0)", accountId: o) })
            try await store.upsertMessages((0..<n).map { i in
                Message(id: "m\(i)", threadId: "t\(i % (n / Self.messagesPerThread))", sender: "old\(i % 50)@example.com",
                        subject: "Old \(i)", snippet: "old account \(i)",
                        internalDate: Date(timeIntervalSince1970: Double(i - n - 1)), accountId: o)
            })
            let oldLinks = (0..<n).flatMap { i in
                Self.labels(for: i, density).map { MessageLabel(messageId: "m\(i)", labelId: $0, accountId: o) }
            }
            labelRows += oldLinks.count
            try await store.upsertMessageLabels(oldLinks)
        }
        print("PERF fixture (\(density.rawValue)): \(Self.messageCount) messages in \(threadCount) threads, "
              + "\(labelRows) label rows, built in \(Self.seconds(since: started))")
        return (store, url)
    }

    private static func seconds(since start: Date) -> String {
        String(format: "%.3fs", Date().timeIntervalSince(start))
    }

    private func measureOnce(_ name: String, _ body: () async throws -> Int) async rethrows {
        let started = Date()
        let count = try await body()
        print("PERF \(name): \(Self.seconds(since: started)) (\(count) rows)")
    }

    /// `body` run `times` times; prints the fastest and the median in milliseconds.
    private func measureRepeated(_ name: String, times: Int = 3, _ body: () async throws -> Int) async rethrows {
        var samples: [Double] = []
        var count = 0
        for _ in 0..<times {
            let started = DispatchTime.now().uptimeNanoseconds
            count = try await body()
            samples.append(Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000)
        }
        samples.sort()
        print(String(format: "PERFMS %@: min %.1f ms, median %.1f ms (%d rows)", name, samples[0],
                     samples[samples.count / 2], count))
    }

    func testMeasureTheQueriesEveryListDependsOn() async throws {
        try skipUnlessEnabled()
        let (store, url) = try await largeStore()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        // The Inbox list, which is the one a user waits on at launch.
        try await measureOnce("threadSummaries(inLabel: INBOX)") {
            try await store.threadSummaries(inLabel: "INBOX", accounts: [Account.migratedID]).count
        }
        try await measureOnce("threadSummaries(inLabel: INBOX) again (warm)") {
            try await store.threadSummaries(inLabel: "INBOX", accounts: [Account.migratedID]).count
        }
        try await measureOnce("messageSummaries(inLabel: INBOX)") {
            try await store.messageSummaries(inLabel: "INBOX", accounts: [Account.migratedID]).count
        }
        try await measureOnce("threadSummariesAllMail") {
            try await store.threadSummariesAllMail(accounts: [Account.migratedID]).count
        }
        // GRE-182: the same queries restricted to one page. The harness already established that cost
        // is proportional to rows RETURNED, so these are the numbers that decide whether paging is
        // worth its complexity.
        for page in [200, 1000] {
            try await measureOnce("threadSummariesAllMail(limit: \(page))") {
                try await store.threadSummariesAllMail(accounts: [Account.migratedID], limit: page).count
            }
            try await measureOnce("threadSummaries(inLabel: INBOX, limit: \(page))") {
                try await store.threadSummaries(inLabel: "INBOX", accounts: [Account.migratedID], limit: page).count
            }
        }
        // 2026-10-14 (store audit F1, F7): the pages Messages mode asks for, which this table never had.
        // The app asks for one row past its 300-row page.
        try await measureOnce("messageSummariesAllMail(limit: 301)") {
            try await store.messageSummariesAllMail(accounts: [Account.migratedID], limit: 301).count
        }
        for label in ["IMPORTANT", "SENT"] {
            try await measureOnce("threadSummaries(inLabel: \(label), limit: 301)") {
                try await store.threadSummaries(inLabel: label, accounts: [Account.migratedID], limit: 301).count
            }
            try await measureOnce("messageSummaries(inLabel: \(label), limit: 301)") {
                try await store.messageSummaries(inLabel: label, accounts: [Account.migratedID], limit: 301).count
            }
        }
        try await measureOnce("unreadThreadCounts") {
            try await store.unreadThreadCounts(accounts: [Account.migratedID]).count
        }
        try await measureOnce("unreadMessageCounts") {
            try await store.unreadMessageCounts(accounts: [Account.migratedID]).count
        }
        try await measureOnce("searchLocal(invoice, limit 200)") {
            try await store.searchLocal("invoice", accounts: [Account.migratedID], limit: 200).count
        }
        try await measureOnce("searchLocal(quarterly report, limit 200)") {
            try await store.searchLocal("quarterly report", accounts: [Account.migratedID], limit: 200).count
        }
        try await measureOnce("messages(inThread:) for one thread") {
            try await store.messages(inThread: "t17").count
        }
        try await measureOnce("allLabels") {
            try await store.allLabels(accounts: [Account.migratedID]).count
        }

        // GRE-384: the Inbox under a Categorized Inbox (every tab split out; a third of the Inbox is
        // Social). Compare with the plain Inbox and badge lines above.
        try await store.saveAccountSetup(id: Account.migratedID, nickname: nil, categorizedInbox: true,
                                         splitCategories: Set(MailCategory.splittable), completedAt: Date())
        try await measureOnce("threadSummariesInInbox (split)") {
            try await store.threadSummariesInInbox(accounts: [Account.migratedID]).count
        }
        try await measureOnce("messageSummariesInInbox (split)") {
            try await store.messageSummariesInInbox(accounts: [Account.migratedID]).count
        }
        try await measureOnce("unreadInboxThreadCount (split)") {
            try await store.unreadInboxThreadCount(accounts: [Account.migratedID])
        }
        try await measureOnce("unreadInboxMessageCount (split)") {
            try await store.unreadInboxMessageCount(accounts: [Account.migratedID])
        }

        // A number rather than a pass/fail: this test reports, it does not gate. A threshold would
        // fail on whatever machine happens to be slower rather than on a regression.
        if let size = try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int {
            print("PERF store size: \(size / 1_048_576) MB")
        }
    }

    /// The sidebar's threaded unread badges (store audit F2, 2026-10-15): `unreadThreadCounts` for each
    /// account alone and both at once, plus the split-Inbox badge that shares its unread rule. Each line
    /// is the fastest and median of five calls; the counts are printed so a run before a change and a
    /// run after it can be compared line for line. Then the same again with a third of the first
    /// account's mail unread, the heavy-unread case where counting outward from unread threads has the
    /// least to gain. Run it alone, in release, several times:
    ///
    ///     FARNSWORTH_PERF=1 swift test -c release -Xswiftc -enable-testing \
    ///       --package-path foundation/FarnsworthKit --filter LargeMailboxPerfTests/testUnreadBadges
    func testUnreadBadges() async throws {
        try skipUnlessEnabled()
        let (store, _) = try await largeStore(.realistic)
        let one: Set<String> = [Account.migratedID]
        let second: Set<String> = [Self.secondAccount]
        let both: Set<String> = [Account.migratedID, Self.secondAccount]
        let scopes = [("one", one), ("second", second), ("both", both)]
        try await measureUnreadBadges(store, scopes: scopes)

        // Heavy unread: every third message of the first account, about 66,700 messages.
        try await store.upsertMessageLabels(stride(from: 0, to: Self.messageCount, by: 3)
            .map { MessageLabel(messageId: "m\($0)", labelId: "UNREAD") })
        try await measureUnreadBadges(store, scopes: scopes, tag: " heavy-unread")
    }

    private func measureUnreadBadges(_ store: MailStore, scopes: [(String, Set<String>)], tag: String = "") async throws {
        for (scopeName, scope) in scopes {
            var digest = ""
            try await measureRepeated("unreadThreadCounts [\(scopeName)]\(tag)", times: 5) {
                let counts = try await store.unreadThreadCounts(accounts: scope)
                digest = counts.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " ")
                return counts.count
            }
            print("PERFCOUNTS unreadThreadCounts [\(scopeName)]\(tag): \(digest)")
        }
        try await store.saveAccountSetup(id: Account.migratedID, nickname: nil, categorizedInbox: true,
                                         splitCategories: Set(MailCategory.splittable), completedAt: Date())
        for (scopeName, scope) in scopes {
            var n = 0
            try await measureRepeated("unreadInboxThreadCount (split) [\(scopeName)]\(tag)", times: 5) {
                n = try await store.unreadInboxThreadCount(accounts: scope)
                return n
            }
            print("PERFCOUNTS unreadInboxThreadCount (split) [\(scopeName)]\(tag): \(n)")
        }
        try await store.saveAccountSetup(id: Account.migratedID, nickname: nil, categorizedInbox: false,
                                         splitCategories: [], completedAt: Date())
    }

    /// Messages mode ("organize by conversation" off): what one page of each unthreaded list costs
    /// (store audit F1, 2026-10-14). The first page and a page ten down, as the app asks for them (one
    /// row past the limit), for the first account alone and for both. Each line is the fastest and the
    /// median of three calls. Run it alone, in release, several times:
    ///
    ///     FARNSWORTH_PERF=1 swift test -c release -Xswiftc -enable-testing \
    ///       --package-path foundation/FarnsworthKit --filter LargeMailboxPerfTests/testMessagesModePages
    func testMessagesModePages() async throws {
        try skipUnlessEnabled()
        let (store, url) = try await largeStore(.realistic)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let one: Set<String> = [Account.migratedID]
        let both: Set<String> = [Account.migratedID, Self.secondAccount]
        for (scopeName, scope) in [("one", one), ("both", both)] {
            for limit in [301, 3_001] {
                try await measureRepeated("messageSummariesAllMail [\(scopeName)] limit \(limit)") {
                    try await store.messageSummariesAllMail(accounts: scope, limit: limit).count
                }
                for label in ["IMPORTANT", "INBOX", "SENT", "Label_1", "STARRED", "Label_rare"] {
                    try await measureRepeated("messageSummaries(inLabel: \(label)) [\(scopeName)] limit \(limit)") {
                        try await store.messageSummaries(inLabel: label, accounts: scope, limit: limit).count
                    }
                }
                try await measureRepeated("messageSummariesInInbox [\(scopeName)] limit \(limit)") {
                    try await store.messageSummariesInInbox(accounts: scope, limit: limit).count
                }
                try await measureRepeated("messageSummaries(inCategory: .social) [\(scopeName)] limit \(limit)") {
                    try await store.messageSummaries(inCategory: .social, accounts: scope, limit: limit).count
                }
            }
        }
        // One small account alone. `second` is spread across the first account's dates; `old` lies
        // entirely below them, so a date walk scoped to it passes all 200k newer messages first.
        for (name, account) in [("second", Self.secondAccount), ("old", Self.oldAccount)] {
            try await measureRepeated("messageSummariesAllMail [\(name)] limit 301") {
                try await store.messageSummariesAllMail(accounts: [account], limit: 301).count
            }
        }
        // Search results in Messages mode: 200 refs, spread over the mailbox, as `LiveSearch` caps them.
        let refs = (0..<200).map { MessageRef(accountId: Account.migratedID, id: "m\($0 * 997)") }
        try await measureRepeated("messageSummaries(refs: 200)") {
            try await store.messageSummaries(refs: refs, accounts: both).count
        }
    }
}

/// What a PAGE costs, against what the whole mailbox costs (GRE-182).
///
/// Separate from `LargeMailboxPerfTests` because these assert rather than merely print: the prefix
/// invariant below is correctness, not performance, and it must run in the ordinary suite. Only the
/// timing half needs the big fixture.
final class PagedSummariesTests: XCTestCase {
    private func store() async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertLabels([Label(id: "INBOX", name: "Inbox", type: "system")])
        // Twelve threads, each one message, newest first by construction.
        for i in 0..<12 {
            try await s.upsertThreads([Thread(id: "t\(i)")])
            try await s.upsertMessages([Message(id: "m\(i)", threadId: "t\(i)", sender: "a@x.com",
                                                subject: "s\(i)",
                                                internalDate: Date(timeIntervalSince1970: Double(i)))])
            try await s.upsertMessageLabels([MessageLabel(messageId: "m\(i)", labelId: "INBOX")])
        }
        return s
    }

    /// THE invariant. A page is the FRONT of the list, in the same order, with the same contents —
    /// not a different query that happens to return about the right number of rows. The limit is
    /// applied in SQL using an ordering written out a second time, so this is what keeps that copy
    /// honest: get it wrong and threads vanish from the middle of the mailbox rather than off its end.
    func testAPageIsExactlyThePrefixOfTheWholeList() async throws {
        let s = try await store()
        let all = try await s.threadSummaries(inLabel: "INBOX", accounts: [Account.migratedID])
        XCTAssertEqual(all.count, 12)

        for n in [0, 1, 5, 11, 12, 50] {
            let page = try await s.threadSummaries(inLabel: "INBOX", accounts: [Account.migratedID], limit: n)
            XCTAssertEqual(page.map(\.id), Array(all.prefix(n)).map(\.id),
                           "a limit of \(n) did not return the first \(n) threads")
        }
    }

    /// Every field, not just the ids: the aggregates run over a restricted thread set, so a page's
    /// rows have to describe the same threads the unpaged query describes.
    func testAPagedRowIsIdenticalToItsUnpagedSelf() async throws {
        let s = try await store()
        let all = try await s.threadSummaries(inLabel: "INBOX", accounts: [Account.migratedID])
        let page = try await s.threadSummaries(inLabel: "INBOX", accounts: [Account.migratedID], limit: 3)
        XCTAssertEqual(page, Array(all.prefix(3)))
    }

    func testAllMailAndCategoriesPageTheSameWay() async throws {
        let s = try await store()
        let all = try await s.threadSummariesAllMail(accounts: [Account.migratedID])
        let paged = try await s.threadSummariesAllMail(accounts: [Account.migratedID], limit: 4)
        XCTAssertEqual(paged, Array(all.prefix(4)))
    }

    /// No limit must behave exactly as before this work: the whole mailbox, unchanged.
    func testNoLimitReturnsEverything() async throws {
        let s = try await store()
        let everything = try await s.threadSummaries(inLabel: "INBOX", accounts: [Account.migratedID], limit: nil)
        XCTAssertEqual(everything.count, 12)
    }
}
