import XCTest
@testable import MailStore

/// A catastrophe budget for the queries every screen waits on (GRE-182).
///
/// This runs in the ORDINARY suite, unlike `LargeMailboxPerfTests`, which needs 200,000 messages and
/// is therefore opt-in. It exists because `unreadThreadCounts` reached **1,091 seconds** with every
/// correctness test green: a correct answer at a catastrophic price is invisible to a correctness
/// suite by construction, and the only thing that saw it was a harness nobody runs by default.
///
/// **These are not performance targets and must never become them.** The expected times here are
/// hundredths of a second and the budget is five whole seconds — roughly a hundredfold margin. A test
/// that fails because a machine is busy teaches people to ignore it, which is worse than having no
/// test; a test that fails only when something has become thousands of times slower is worth its
/// seconds. If one of these ever fires, the number to look at is in `LargeMailboxPerfTests`.
///
/// The fixture is sized for exactly that. 20,000 messages is enough that the specific regression this
/// was written after would have blown the budget (it scales with rows times threads, so about 11s
/// here), and small enough to cost the suite a couple of seconds.
final class PerfBudgetTests: XCTestCase {
    private static let messageCount = 20_000
    private static let messagesPerThread = 4
    /// A hundredfold margin over the measured cost, so only a catastrophe fires this.
    private static let budget: TimeInterval = 5

    /// On disk, not in memory: an in-memory database hides exactly the I/O the indexes exist to avoid.
    private func fixture() async throws -> (MailStore, URL) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("farnsworth-budget-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("mail.sqlite")
        let store = try MailStore.onDisk(at: url, queue: .ephemeral())
        try await store.upsertLabels([Label(id: "INBOX", name: "Inbox", type: "system"),
                                      Label(id: "UNREAD", name: "Unread", type: "system"),
                                      Label(id: "TRASH", name: "Trash", type: "system"),
                                      Label(id: "CATEGORY_SOCIAL", name: "Social", type: "system"),
                                      Label(id: "CATEGORY_PROMOTIONS", name: "Promotions", type: "system")])
        // Built by `map` rather than declared with a type: in TYPE position `Thread` is ambiguous
        // with Foundation's, while the initialiser resolves fine. `LargeMailboxPerfTests` does the
        // same thing for the same reason.
        let threadCount = Self.messageCount / Self.messagesPerThread
        let threads = (0..<threadCount).map { Thread(id: "t\($0)") }
        var messages: [Message] = [], links: [MessageLabel] = []
        for i in 0..<Self.messageCount {
            let t = i / Self.messagesPerThread
            messages.append(Message(id: "m\(i)", threadId: "t\(t)", sender: "s\(i % 97)@x.com",
                                    subject: "subject \(t)", snippet: "snippet \(i)",
                                    internalDate: Date(timeIntervalSince1970: Double(i))))
            links.append(MessageLabel(messageId: "m\(i)", labelId: "INBOX"))
            if i % 5 == 0 { links.append(MessageLabel(messageId: "m\(i)", labelId: "UNREAD")) }
            if i % 23 == 0 { links.append(MessageLabel(messageId: "m\(i)", labelId: "TRASH")) }
            // GRE-384: a third Social and a seventh Promotions, so the split Inbox clause has real rows
            // to exclude rather than probing an index that never matches.
            if i % 3 == 0 { links.append(MessageLabel(messageId: "m\(i)", labelId: "CATEGORY_SOCIAL")) }
            if i % 7 == 1 { links.append(MessageLabel(messageId: "m\(i)", labelId: "CATEGORY_PROMOTIONS")) }
        }
        try await store.upsertThreads(threads)
        try await store.upsertMessages(messages)
        try await store.upsertMessageLabels(links)
        return (store, dir)
    }

    private func within(_ name: String, _ body: () async throws -> Void) async throws {
        let started = Date()
        try await body()
        let took = Date().timeIntervalSince(started)
        XCTAssertLessThan(took, Self.budget,
                          "\(name) took \(String(format: "%.2f", took))s on \(Self.messageCount) "
                              + "messages. This is a catastrophe budget, not a target: something is "
                              + "orders of magnitude slower than it was. Run LargeMailboxPerfTests.")
    }

    func testTheQueriesEveryScreenWaitsOnStayWithinACatastropheBudget() async throws {
        let (store, dir) = try await fixture()
        defer { try? FileManager.default.removeItem(at: dir) }

        // The one that reached 1,091s. It draws the sidebar's badges on every sync.
        try await within("unreadThreadCounts") { _ = try await store.unreadThreadCounts(accounts: [Account.migratedID]) }
        try await within("unreadMessageCounts") { _ = try await store.unreadMessageCounts(accounts: [Account.migratedID]) }
        // What notifications read on every sync, both settings (2026-09-29).
        try await within("unreadInboxMessages") {
            _ = try await store.unreadInboxMessages(arrivedAfter: .distantPast, accounts: [Account.migratedID])
        }
        try await within("unreadMessages") {
            _ = try await store.unreadMessages(arrivedAfter: .distantPast, accounts: [Account.migratedID])
        }
        try await within("threadSummaries(inLabel:)") {
            _ = try await store.threadSummaries(inLabel: "INBOX", accounts: [Account.migratedID])
        }
        try await within("threadSummariesAllMail") { _ = try await store.threadSummariesAllMail(accounts: [Account.migratedID]) }
        try await within("messageSummaries(inLabel:)") {
            _ = try await store.messageSummaries(inLabel: "INBOX", accounts: [Account.migratedID])
        }
        // What the list actually asks for since it pages (2026-09-28): the first page and a page a
        // long way down. The unlimited calls above stay, as the worst case a page can approach.
        for limit in [300, 3_000] {
            try await within("threadSummaries(inLabel:, limit: \(limit))") {
                _ = try await store.threadSummaries(inLabel: "INBOX", accounts: [Account.migratedID], limit: limit)
            }
            try await within("threadSummariesAllMail(limit: \(limit))") {
                _ = try await store.threadSummariesAllMail(accounts: [Account.migratedID], limit: limit)
            }
            try await within("messageSummaries(inLabel:, limit: \(limit))") {
                _ = try await store.messageSummaries(inLabel: "INBOX", accounts: [Account.migratedID], limit: limit)
            }
            // Messages mode's All Mail page (store audit F1, 2026-10-14), which this list lacked.
            try await within("messageSummariesAllMail(limit: \(limit))") {
                _ = try await store.messageSummariesAllMail(accounts: [Account.migratedID], limit: limit)
            }
        }
    }

    /// GRE-578: the Spotlight indexer's reads. A backfill page from the OLDEST end (the deepest a cursor
    /// gets), and a full drain of the change log after the whole store was recorded: tracking on while
    /// 20,000 messages are written, then 500 changes at a time read by pair until none are left.
    func testSpotlightIndexingStaysWithinACatastropheBudget() async throws {
        let (store, dir) = try await fixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        try await within("messageSummariesForIndexing (oldest page)") {
            _ = try await store.messageSummariesForIndexing(
                olderThan: IndexCursor(date: Date(timeIntervalSince1970: 600), id: "m600"), limit: 500)
        }
        try await store.startTrackingIndexChanges()
        try await within("recording 20,000 changes") {
            try await store.deleteMessages(ids: (0..<Self.messageCount).map { "m\($0)" }, accountId: Account.migratedID)
        }
        try await within("draining 20,000 changes") {
            while true {
                let batch = try await store.pendingIndexChanges(limit: 500)
                guard !batch.isEmpty else { break }
                _ = try await store.messageSummaries(refs: batch.map(\.ref), accounts: [Account.migratedID])
                try await store.acknowledgeIndexChanges(batch)
            }
        }
    }

    /// GRE-384: the same budget for the Inbox under a Categorized Inbox, which appends a `NOT EXISTS`
    /// probe per candidate message. Reasoned to be an index lookup; this is where that is checked.
    func testTheCategorizedInboxStaysWithinACatastropheBudget() async throws {
        let (store, dir) = try await fixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        try await store.saveAccountSetup(id: Account.migratedID, nickname: nil, categorizedInbox: true,
                                         splitCategories: Set(MailCategory.splittable), completedAt: Date())
        let scope: Set<String> = [Account.migratedID]
        try await within("threadSummariesInInbox (split)") { _ = try await store.threadSummariesInInbox(accounts: scope) }
        try await within("messageSummariesInInbox (split)") { _ = try await store.messageSummariesInInbox(accounts: scope) }
        try await within("unreadInboxThreadCount (split)") { _ = try await store.unreadInboxThreadCount(accounts: scope) }
        try await within("unreadInboxMessageCount (split)") { _ = try await store.unreadInboxMessageCount(accounts: scope) }
    }
}
