import XCTest
@testable import MailStore

/// Message and thread identity is `(accountId, id)` (GRE-205): Gmail ids are per mailbox and
/// time-derived, so two accounts CAN hold the same id (`evidence/2026-09-23-gmail-id-structure.md`).
/// Every list, tab and badge must therefore match a label row, a trash row and a thread on the full
/// PAIR. These fixtures plant the collision in the shape of each defect, with BOTH accounts in scope
/// at once (the unified default), because a single-account scope has nothing inside it to leak from.
///
/// Two shapes, kept apart so each failure names one cause:
/// - SAME MESSAGE ID, different thread ids: one account's label or TRASH row on "dup" must not
///   decide whether the other account's "dup" is listed.
/// - SAME THREAD ID, different message ids: one account's message qualifying thread "t" must not put
///   the other account's thread "t" in the list (selection partitioned by `(accountId, threadId)`).
final class CompositeKeyListTests: XCTestCase {
    private let a = Account.migratedID
    private let b = "second"
    private var both: Set<String> { [a, b] }
    private static let labels = ["INBOX", "UNREAD", "TRASH", "SPAM", "STARRED", "CATEGORY_SOCIAL",
                                 "CATEGORY_PROMOTIONS", "CATEGORY_UPDATES", "CATEGORY_FORUMS"]

    /// `link` resolves a colliding message id to the alphabetically first account, so every label
    /// here is written directly (the helper `ScopedListTests` and `CategorizedInboxQueryTests` use).
    private func linkDirect(_ s: MailStore, _ messageId: String, _ labelId: String, _ accountId: String) async throws {
        try await s.dbWriter.write { db in
            try db.execute(sql: """
                INSERT INTO message_label (messageId, labelId, accountId) VALUES (?, ?, ?)
                ON CONFLICT DO NOTHING
                """, arguments: [messageId, labelId, accountId])
        }
    }

    private func emptyStore() async throws -> MailStore {
        let s = try MailStore()
        for (index, account) in [a, b].enumerated() {
            try await s.upsertAccount(Account(id: account, email: "\(account)@x.com", sortIndex: index))
            try await s.upsertLabels(Self.labels.map { Label(id: $0, name: $0, type: "system", accountId: account) })
        }
        return s
    }

    private func message(_ s: MailStore, id: String, thread: String, account: String, labels: [String],
                         date: Double) async throws {
        try await s.upsertThreads([Thread(id: thread, accountId: account)])
        try await s.upsertMessages([Message(id: id, threadId: thread, sender: "\(account)@x.com",
                                            subject: "\(account) \(thread)", snippet: "s",
                                            internalDate: Date(timeIntervalSince1970: date), accountId: account)])
        for label in labels { try await linkDirect(s, id, label, account) }
    }

    /// Same message id "dup" in both accounts, in threads "a-t" and "b-t". Account A's copy carries
    /// `aLabels`, account B's copy `bLabels`.
    private func sharedMessage(aLabels: [String], bLabels: [String]) async throws -> MailStore {
        let s = try await emptyStore()
        try await message(s, id: "dup", thread: "a-t", account: a, labels: aLabels, date: 1_000)
        try await message(s, id: "dup", thread: "b-t", account: b, labels: bLabels, date: 2_000)
        return s
    }

    /// Same thread id "t" in both accounts, holding messages "a-m" and "b-m".
    private func sharedThread(aLabels: [String], bLabels: [String]) async throws -> MailStore {
        let s = try await emptyStore()
        try await message(s, id: "a-m", thread: "t", account: a, labels: aLabels, date: 1_000)
        try await message(s, id: "b-m", thread: "t", account: b, labels: bLabels, date: 2_000)
        return s
    }

    private func subjects(_ rows: [ThreadSummary]) -> [String] { rows.compactMap(\.subject).sorted() }

    // MARK: Same message id: one account's TRASH must not hide the other's copy

    func testAnotherAccountsTrashOnASharedMessageIDDoesNotHideThisAccountsInboxCopy() async throws {
        let s = try await sharedMessage(aLabels: ["INBOX", "TRASH"], bLabels: ["INBOX"])
        let threads = try await s.threadSummaries(inLabel: "INBOX", accounts: both)
        XCTAssertEqual(subjects(threads), ["second b-t"], "account A's TRASH hid account B's Inbox thread")
        let split = try await s.threadSummariesInInbox(accounts: both)
        XCTAssertEqual(subjects(split), ["second b-t"])
        let messages = try await s.messageSummaries(inLabel: "INBOX", accounts: both)
        XCTAssertEqual(messages.map(\.threadId), ["b-t"], "account A's TRASH hid account B's Inbox message")
        let splitMessages = try await s.messageSummariesInInbox(accounts: both)
        XCTAssertEqual(splitMessages.map(\.threadId), ["b-t"])
    }

    func testAnotherAccountsTrashOnASharedMessageIDDoesNotHideThisAccountsCategoryCopy() async throws {
        let s = try await sharedMessage(aLabels: ["INBOX", "CATEGORY_SOCIAL", "TRASH"],
                                        bLabels: ["INBOX", "CATEGORY_SOCIAL"])
        let threads = try await s.threadSummaries(inCategory: .social, accounts: both)
        XCTAssertEqual(subjects(threads), ["second b-t"], "account A's TRASH hid account B's Social thread")
        let messages = try await s.messageSummaries(inCategory: .social, accounts: both)
        XCTAssertEqual(messages.map(\.threadId), ["b-t"])
    }

    /// The badge side of the same collision. These counts already matched the pair before this slice
    /// (GRE-205 fix round 1); pinned here so the list and its badge are proven to agree.
    func testTheUnreadBadgesCountOnlyTheUntrashedAccountsCopy() async throws {
        let s = try await sharedMessage(aLabels: ["INBOX", "UNREAD", "TRASH"], bLabels: ["INBOX", "UNREAD"])
        let threadBadge = try await s.unreadThreadCounts(accounts: both)["INBOX"]
        XCTAssertEqual(threadBadge, 1)
        let messageBadge = try await s.unreadMessageCounts(accounts: both)["INBOX"]
        XCTAssertEqual(messageBadge, 1)
        let splitThreadBadge = try await s.unreadInboxThreadCount(accounts: both)
        XCTAssertEqual(splitThreadBadge, 1)
        let splitMessageBadge = try await s.unreadInboxMessageCount(accounts: both)
        XCTAssertEqual(splitMessageBadge, 1)
        let rows = try await s.threadSummaries(inLabel: "INBOX", accounts: both)
        XCTAssertEqual(rows.map(\.unreadCount), [1])
    }

    // MARK: Same message id: one account's LABEL must not list the other's copy

    func testAnotherAccountsLabelOnASharedMessageIDDoesNotListThisAccountsCopy() async throws {
        let s = try await sharedMessage(aLabels: ["STARRED"], bLabels: [])
        let threads = try await s.threadSummaries(inLabel: "STARRED", accounts: both)
        XCTAssertEqual(subjects(threads), ["primary a-t"], "account A's STARRED listed account B's thread")
        let messages = try await s.messageSummaries(inLabel: "STARRED", accounts: both)
        XCTAssertEqual(messages.map(\.threadId), ["a-t"], "account A's STARRED listed account B's message")
    }

    /// `messages(withLabel:accountId:)` (a test-facing read) joins on the pair too.
    ///
    /// Fix round 1: the previous version of this test put STARRED on account A and queried with no
    /// account named at all, through a test-only shorthand that happened to default to A -- so it
    /// passed whether or not the join carried `AND message_label.accountId = message.accountId`, since
    /// the outer `accountId: a` filter (added by the shorthand) already excluded B's copy regardless.
    /// Inverted here: B carries STARRED, A does not, and BOTH accounts are queried explicitly, so a
    /// join that dropped its account condition would leak B's STARRED association onto A's
    /// same-id row and this would catch it.
    func testMessagesWithALabelAreOnlyTheCopiesCarryingIt() async throws {
        let s = try await sharedMessage(aLabels: [], bLabels: ["STARRED"])
        let starredA = try await s.messages(withLabel: "STARRED", accountId: a)
        XCTAssertTrue(starredA.isEmpty, "account A's STARRED read returned account B's copy")
        let starredB = try await s.messages(withLabel: "STARRED", accountId: b)
        XCTAssertEqual(starredB.map(\.accountId), [b], "account B's own STARRED copy was not returned")
    }

    func testAnotherAccountsCategoryOnASharedMessageIDDoesNotPutThisAccountsCopyInTheTab() async throws {
        let s = try await sharedMessage(aLabels: ["INBOX", "CATEGORY_SOCIAL"], bLabels: ["INBOX"])
        let threads = try await s.threadSummaries(inCategory: .social, accounts: both)
        XCTAssertEqual(subjects(threads), ["primary a-t"])
        let messages = try await s.messageSummaries(inCategory: .social, accounts: both)
        XCTAssertEqual(messages.map(\.threadId), ["a-t"])
        let primary = try await s.threadSummaries(inCategory: .primary, accounts: both)
        XCTAssertEqual(subjects(primary), ["second b-t"], "account A's Social label hid B's copy from Primary")
        let primaryMessages = try await s.messageSummaries(inCategory: .primary, accounts: both)
        XCTAssertEqual(primaryMessages.map(\.threadId), ["b-t"])
    }

    func testAnotherAccountsSpamOnASharedMessageIDDoesNotHideThisAccountsAllMailCopy() async throws {
        let s = try await sharedMessage(aLabels: ["SPAM"], bLabels: [])
        let threads = try await s.threadSummariesAllMail(accounts: both)
        XCTAssertEqual(subjects(threads), ["second b-t"], "account A's SPAM hid account B's thread from All Mail")
        let messages = try await s.messageSummariesAllMail(accounts: both)
        XCTAssertEqual(messages.map(\.threadId), ["b-t"])
    }

    func testArrivalsIgnoreAnotherAccountsUnreadOnASharedMessageID() async throws {
        let s = try await sharedMessage(aLabels: ["INBOX", "UNREAD"], bLabels: ["INBOX"])
        let arrivals = try await s.unreadInboxMessages(arrivedAfter: Date(timeIntervalSince1970: 0), accounts: both)
        XCTAssertEqual(arrivals.map(\.threadId), ["a-t"], "account A's UNREAD announced account B's read message")
    }

    // MARK: Same thread id: selection is partitioned by (accountId, threadId)

    func testAThreadInOneAccountsInboxDoesNotListTheOtherAccountsSameNamedThread() async throws {
        let s = try await sharedThread(aLabels: ["INBOX"], bLabels: [])
        let threads = try await s.threadSummaries(inLabel: "INBOX", accounts: both)
        XCTAssertEqual(subjects(threads), ["primary t"], "account B's archived thread was listed because A's is in the Inbox")
        let limited = try await s.threadSummaries(inLabel: "INBOX", accounts: both, limit: 10)
        XCTAssertEqual(subjects(limited), ["primary t"])
        let split = try await s.threadSummariesInInbox(accounts: both)
        XCTAssertEqual(subjects(split), ["primary t"])
    }

    func testAThreadInOneAccountsCategoryDoesNotListTheOtherAccountsSameNamedThread() async throws {
        let s = try await sharedThread(aLabels: ["INBOX", "CATEGORY_SOCIAL"], bLabels: ["INBOX"])
        let social = try await s.threadSummaries(inCategory: .social, accounts: both)
        XCTAssertEqual(subjects(social), ["primary t"])
        let primary = try await s.threadSummaries(inCategory: .primary, accounts: both)
        XCTAssertEqual(subjects(primary), ["second t"])
    }

    func testAThreadInOneAccountsAllMailDoesNotListTheOtherAccountsSpamThread() async throws {
        let s = try await sharedThread(aLabels: ["SPAM"], bLabels: [])
        let threads = try await s.threadSummariesAllMail(accounts: both)
        XCTAssertEqual(subjects(threads), ["second t"], "account A's spam thread was listed because B's is in All Mail")
        let limited = try await s.threadSummariesAllMail(accounts: both, limit: 10)
        XCTAssertEqual(subjects(limited), ["second t"])
    }

    /// The badge side of the thread collision, already keyed on the pair (GRE-205 fix round 1).
    func testTheInboxBadgeCountsOnlyTheInboxAccountsSameNamedThread() async throws {
        let s = try await sharedThread(aLabels: ["INBOX", "UNREAD"], bLabels: ["UNREAD"])
        let badge = try await s.unreadThreadCounts(accounts: both)["INBOX"]
        XCTAssertEqual(badge, 1)
        let split = try await s.unreadInboxThreadCount(accounts: both)
        XCTAssertEqual(split, 1)
        let rows = try await s.threadSummaries(inLabel: "INBOX", accounts: both)
        XCTAssertEqual(rows.map(\.unreadCount), [1])
    }

    /// A same-named thread in BOTH accounts' Inboxes is two rows, each described by its own mail.
    func testTwoAccountsSameNamedThreadsInTheInboxAreTwoRows() async throws {
        let s = try await sharedThread(aLabels: ["INBOX"], bLabels: ["INBOX", "UNREAD"])
        let threads = try await s.threadSummaries(inLabel: "INBOX", accounts: both)
        XCTAssertEqual(subjects(threads), ["primary t", "second t"])
        XCTAssertEqual(threads.map(\.messageCount), [1, 1])
        XCTAssertEqual(threads.map(\.unreadCount).sorted(), [0, 1])
    }
}
