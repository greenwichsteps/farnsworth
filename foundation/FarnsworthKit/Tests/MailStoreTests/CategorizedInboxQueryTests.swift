import XCTest
@testable import MailStore

/// GRE-384: each account's Inbox follows its own Categorized Inbox rule, inside the query.
///
/// Both accounts hold the same Inbox shape, all unread: one plain message, one Social, one Promotions.
/// Ids are prefixed by account ("a-", "b-") so `upsertMessageLabels`, which takes the account from the
/// message, files every label on the right account. The one collision test plants its rows directly.
final class CategorizedInboxQueryTests: XCTestCase {
    private let both: Set<String> = [Account.migratedID, "second"]
    private static let labels = ["INBOX", "UNREAD", "TRASH", "CATEGORY_SOCIAL", "CATEGORY_PROMOTIONS",
                                 "CATEGORY_UPDATES", "CATEGORY_FORUMS"]

    private func store() async throws -> MailStore {
        let s = try MailStore()
        for (index, account) in [Account.migratedID, "second"].enumerated() {
            try await s.upsertAccount(Account(id: account, email: "\(account)@x.com", sortIndex: index))
            try await s.upsertLabels(Self.labels.map { Label(id: $0, name: $0, type: "system", accountId: account) })
            let prefix = index == 0 ? "a" : "b"
            for (offset, kind) in ["plain", "social", "promo"].enumerated() {
                let thread = "\(prefix)-\(kind)"
                try await s.upsertThreads([Thread(id: thread, accountId: account)])
                try await s.upsertMessages([Message(id: "\(thread)-m", threadId: thread, sender: "x@y.com",
                                                    subject: thread,
                                                    internalDate: Date(timeIntervalSince1970: Double(100 * index + offset)),
                                                    accountId: account)])
                var links = [MessageLabel(messageId: "\(thread)-m", labelId: "INBOX", accountId: account),
                             MessageLabel(messageId: "\(thread)-m", labelId: "UNREAD", accountId: account)]
                if kind == "social" {
                    links.append(MessageLabel(messageId: "\(thread)-m", labelId: "CATEGORY_SOCIAL", accountId: account))
                }
                if kind == "promo" {
                    links.append(MessageLabel(messageId: "\(thread)-m", labelId: "CATEGORY_PROMOTIONS", accountId: account))
                }
                try await s.upsertMessageLabels(links)
            }
        }
        return s
    }

    private func categorize(_ s: MailStore, _ account: String, _ tabs: Set<MailCategory>) async throws {
        try await s.saveAccountSetup(id: account, nickname: nil, categorizedInbox: true,
                                     splitCategories: tabs, completedAt: Date())
    }

    /// `link` resolves a colliding message id to the alphabetically first account, so a label for the
    /// SECOND account's copy has to be written directly (the same helper `ScopedListTests` uses).
    private func linkDirect(_ s: MailStore, _ messageId: String, _ labelId: String, _ accountId: String) async throws {
        try await s.dbWriter.write { db in
            try db.execute(sql: """
                INSERT INTO message_label (messageId, labelId, accountId) VALUES (?, ?, ?)
                ON CONFLICT DO NOTHING
                """, arguments: [messageId, labelId, accountId])
        }
    }

    private func inboxThreads(_ s: MailStore, _ scope: Set<String>) async throws -> Set<String> {
        Set(try await s.threadSummariesInInbox(accounts: scope).map(\.id))
    }

    /// Review Focus 1: with nothing split the new reads ARE the old ones, rows and badges, both modes.
    func testAnUnsplitInboxIsExactlyTheInboxLabel() async throws {
        let s = try await store()
        let threads = try await s.threadSummariesInInbox(accounts: both)
        let labelThreads = try await s.threadSummaries(inLabel: "INBOX", accounts: both)
        XCTAssertEqual(threads, labelThreads)
        XCTAssertEqual(threads.count, 6)
        let messages = try await s.messageSummariesInInbox(accounts: both)
        let labelMessages = try await s.messageSummaries(inLabel: "INBOX", accounts: both)
        XCTAssertEqual(messages, labelMessages)
        let threadBadge = try await s.unreadInboxThreadCount(accounts: both)
        let labelThreadBadge = try await s.unreadThreadCounts(accounts: both)["INBOX"]
        XCTAssertEqual(threadBadge, labelThreadBadge)
        XCTAssertEqual(threadBadge, 6)
        let messageBadge = try await s.unreadInboxMessageCount(accounts: both)
        let labelMessageBadge = try await s.unreadMessageCounts(accounts: both)["INBOX"]
        XCTAssertEqual(messageBadge, labelMessageBadge)
    }

    func testACategorizedAccountsInboxHidesItsSplitTabs() async throws {
        let s = try await store()
        try await categorize(s, Account.migratedID, [.social, .promotions])
        let inbox = try await inboxThreads(s, [Account.migratedID])
        XCTAssertEqual(inbox, ["a-plain"])
    }

    /// The cross-contamination shape: both accounts in scope at once, only one categorized.
    func testUnderAllAccountsEachAccountKeepsItsOwnRule() async throws {
        let s = try await store()
        try await categorize(s, Account.migratedID, [.social, .promotions])
        let inbox = try await inboxThreads(s, both)
        XCTAssertEqual(inbox, ["a-plain", "b-plain", "b-social", "b-promo"])
    }

    /// Spec §6.1: a tab the account did not tick stays in its Inbox, as Gmail shows a hidden tab's
    /// mail in Primary. Otherwise that mail would be in neither the Inbox nor any tab.
    func testATabLeftOffStaysInTheInbox() async throws {
        let s = try await store()
        try await categorize(s, Account.migratedID, [.social])
        let inbox = try await inboxThreads(s, [Account.migratedID])
        XCTAssertEqual(inbox, ["a-plain", "a-promo"])
    }

    func testOnWithNothingTickedShowsTheWholeInbox() async throws {
        let s = try await store()
        try await categorize(s, Account.migratedID, [])
        let inbox = try await inboxThreads(s, [Account.migratedID])
        XCTAssertEqual(inbox, ["a-plain", "a-social", "a-promo"])
    }

    /// Review Focus 2: account A's copy of message "dup" is Social, account B's copy is not. Only A
    /// splits Social, so B's copy must stay in the Inbox. Distinct THREAD ids on purpose: a colliding
    /// thread id is the pre-existing residual in spec §5, not what this test is about.
    func testTheExclusionMatchesTheAccountAndNotOnlyTheMessageID() async throws {
        let s = try await store()
        for (account, thread) in [(Account.migratedID, "a-dup"), ("second", "b-dup")] {
            try await s.upsertThreads([Thread(id: thread, accountId: account)])
            try await s.upsertMessages([Message(id: "dup", threadId: thread, subject: thread,
                                                internalDate: Date(timeIntervalSince1970: 50),
                                                accountId: account)])
            try await linkDirect(s, "dup", "INBOX", account)
        }
        try await linkDirect(s, "dup", "CATEGORY_SOCIAL", Account.migratedID)
        try await categorize(s, Account.migratedID, [.social])

        let threads = try await inboxThreads(s, both)
        XCTAssertTrue(threads.contains("b-dup"), "account A's Social label hid account B's message")
        XCTAssertFalse(threads.contains("a-dup"))
        let messages = try await s.messageSummariesInInbox(accounts: both).filter { $0.id == "dup" }
        XCTAssertEqual(messages.map(\.threadId), ["b-dup"])
    }

    func testMessageModeFollowsTheSameRule() async throws {
        let s = try await store()
        try await categorize(s, Account.migratedID, [.social, .promotions])
        let ids = Set(try await s.messageSummariesInInbox(accounts: both).map(\.id))
        XCTAssertEqual(ids, ["a-plain-m", "b-plain-m", "b-social-m", "b-promo-m"])
    }

    /// The Inbox badge counts what the Inbox shows, in both modes and both scopes.
    func testTheInboxBadgesCountWhatTheSplitInboxShows() async throws {
        let s = try await store()
        try await categorize(s, Account.migratedID, [.social, .promotions])
        let threadsBoth = try await s.unreadInboxThreadCount(accounts: both)
        let messagesBoth = try await s.unreadInboxMessageCount(accounts: both)
        let threadsOne = try await s.unreadInboxThreadCount(accounts: [Account.migratedID])
        let messagesOne = try await s.unreadInboxMessageCount(accounts: [Account.migratedID])
        XCTAssertEqual(threadsBoth, 4)
        XCTAssertEqual(messagesBoth, 4)
        XCTAssertEqual(threadsOne, 1)
        XCTAssertEqual(messagesOne, 1)
    }

    func testTrashedMailStaysOutOfTheSplitInbox() async throws {
        let s = try await store()
        try await s.upsertMessageLabels([MessageLabel(messageId: "a-plain-m", labelId: "TRASH")])
        try await categorize(s, Account.migratedID, [.social, .promotions])
        let inbox = try await inboxThreads(s, [Account.migratedID])
        XCTAssertEqual(inbox, [])
        let threadBadge = try await s.unreadInboxThreadCount(accounts: [Account.migratedID])
        let messageBadge = try await s.unreadInboxMessageCount(accounts: [Account.migratedID])
        XCTAssertEqual(threadBadge, 0)
        XCTAssertEqual(messageBadge, 0)
    }

    /// Review Focus 1, the SQL rather than the rows: with nothing split the Inbox reads issue the
    /// label mailbox's own statement, label bound as a parameter and all. Rows alone cannot see an
    /// inlined `'INBOX'`, which gives the planner different inputs while returning the same answer.
    func testAnUnsplitInboxIssuesTheLabelMailboxSQL() {
        let threaded = MailStore.inboxThreadIDsSQL(.unsplit, accounts: both)
        let label = MailStore.labelThreadIDsSQL("INBOX")
        XCTAssertEqual(threaded.sql, label.sql)
        XCTAssertEqual(threaded.arguments, label.arguments)
        let messages = MailStore.inboxMessageFilter(.unsplit, accounts: both)
        let labelMessages = MailStore.labelMessageFilter("INBOX")
        XCTAssertEqual(messages.sql, labelMessages.sql)
        XCTAssertEqual(messages.arguments, labelMessages.arguments)
    }

    /// Preflight note 12: a trashed Inbox message carrying a category is hidden from the Inbox, so it
    /// must not surface in that category's tab either, or it is in the tab and nowhere else. Both
    /// accounts in scope, only account A's copy trashed: B's Social mail must still show.
    ///
    /// A's Social thread also holds a later, untrashed, uncategorized Inbox reply. Without it the
    /// threaded half could not fail: a thread whose every message is trashed has no visible message
    /// to describe it, so `summariesViaSQL` drops its row whether or not the tab excluded it.
    func testATrashedMessageStaysOutOfItsCategoryTab() async throws {
        let s = try await store()
        try await s.upsertMessages([Message(id: "a-social-m2", threadId: "a-social", subject: "a-social",
                                            internalDate: Date(timeIntervalSince1970: 10),
                                            accountId: Account.migratedID)])
        try await s.upsertMessageLabels([MessageLabel(messageId: "a-social-m2", labelId: "INBOX"),
                                         MessageLabel(messageId: "a-social-m", labelId: "TRASH")])
        try await categorize(s, Account.migratedID, [.social])
        try await categorize(s, "second", [.social])
        let threads = Set(try await s.threadSummaries(inCategory: .social, accounts: both).map(\.id))
        XCTAssertEqual(threads, ["b-social"])
        let messages = Set(try await s.messageSummaries(inCategory: .social, accounts: both).map(\.id))
        XCTAssertEqual(messages, ["b-social-m"])
    }

    /// The split thread badge uses the shared thread-unread rule (`unreadLiveCTE`), not a copy: a
    /// thread whose only UNREAD message is trashed is not unread, even though its other, read message
    /// keeps it in the Inbox. Split on for both accounts so the badge takes the split path.
    func testTheSplitThreadBadgeFollowsTheSharedUnreadRule() async throws {
        let s = try await store()
        try await s.upsertMessages([Message(id: "a-plain-m2", threadId: "a-plain", subject: "a-plain",
                                            internalDate: Date(timeIntervalSince1970: 5),
                                            accountId: Account.migratedID)])
        try await s.upsertMessageLabels([MessageLabel(messageId: "a-plain-m2", labelId: "UNREAD"),
                                         MessageLabel(messageId: "a-plain-m2", labelId: "TRASH")])
        try await s.dbWriter.write { db in
            try db.execute(sql: "DELETE FROM message_label WHERE messageId = 'a-plain-m' AND labelId = 'UNREAD'")
        }
        try await categorize(s, Account.migratedID, [.social])
        try await categorize(s, "second", [.social])
        let badge = try await s.unreadInboxThreadCount(accounts: both)
        XCTAssertEqual(badge, 3, "a-promo, b-plain, b-promo; a-plain's only unread message is trashed")
    }

    /// Final review M1: new-mail notifications are Inbox mail, so they follow each account's split.
    /// Account A splits out Social, B does not: A's new Social message is not Inbox mail and must not
    /// announce itself as such, while B's identical one still does. Every fixture message is unread
    /// and dated after the epoch watermark, so only the split can remove a row.
    func testArrivalsFollowEachAccountsSplit() async throws {
        let s = try await store()
        try await categorize(s, Account.migratedID, [.social])

        let arrivals = try await s.unreadInboxMessages(arrivedAfter: Date(timeIntervalSince1970: -1), accounts: both)

        XCTAssertEqual(Set(arrivals.map(\.id)),
                       ["a-plain-m", "a-promo-m", "b-plain-m", "b-social-m", "b-promo-m"],
                       "a split-out tab's mail announced itself as Inbox mail, or the other account's did not")
    }

    // MARK: - GRE-528: whether the Inbox holds a CARRIED row, by the Inbox's own rule

    /// A selected row carried past the loaded page is re-read by ref, and whether it still belongs was
    /// judged from its labels, which cannot see the per-account split: a conversation recategorised to a
    /// split tab stayed in the Inbox while selected. `inboxHolds` asks the Inbox query itself, so it
    /// agrees with the list by construction, split and per-account.
    func testInboxHoldsAnswersByEachAccountsOwnSplit() async throws {
        let s = try await store()
        try await categorize(s, Account.migratedID, [.social])   // A splits Social; B splits nothing
        let refs = ["a-plain", "a-social", "a-promo"].map { MessageRef(accountId: Account.migratedID, id: $0) }
            + ["b-plain", "b-social", "b-promo"].map { MessageRef(accountId: "second", id: $0) }

        let held = try await s.inboxHolds(threads: refs, accounts: both)

        XCTAssertEqual(held, Set(refs).subtracting([MessageRef(accountId: Account.migratedID, id: "a-social")]))
        let listed = try await s.threadSummariesInInbox(accounts: both)
        XCTAssertEqual(held, Set(listed.map { MessageRef(accountId: $0.accountId, id: $0.id) }).intersection(refs),
                       "it must agree with the Inbox list itself")
    }

    func testInboxHoldsForMessagesAnswersByEachAccountsOwnSplit() async throws {
        let s = try await store()
        try await categorize(s, "second", [.promotions])
        let refs = [MessageRef(accountId: Account.migratedID, id: "a-promo-m"),
                    MessageRef(accountId: "second", id: "b-promo-m"),
                    MessageRef(accountId: "second", id: "b-plain-m")]

        let held = try await s.inboxHolds(messages: refs, accounts: both)

        XCTAssertEqual(held, [MessageRef(accountId: Account.migratedID, id: "a-promo-m"),
                              MessageRef(accountId: "second", id: "b-plain-m")])
    }

    /// Only refs in scope, and only refs asked about.
    func testInboxHoldsStaysInsideItsScopeAndItsRefs() async throws {
        let s = try await store()
        let held = try await s.inboxHolds(threads: [MessageRef(accountId: "second", id: "b-plain")],
                                          accounts: [Account.migratedID])
        XCTAssertEqual(held, [])
        let none = try await s.inboxHolds(threads: [], accounts: both)
        XCTAssertEqual(none, [])
    }
}
