import XCTest
@testable import MailStore

/// The message-level reads and the one message-level mutation non-threaded mode needs (GRE-448 §6.3).
final class MessageLevelStoreTests: XCTestCase {
    /// T1 holds M1 and M2; T2 holds M3. No message carries a label until a test adds one.
    private func store() async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertLabels(["INBOX", "UNREAD", "STARRED", "CATEGORY_PERSONAL", "CATEGORY_SOCIAL",
                                  "CATEGORY_PROMOTIONS", "CATEGORY_UPDATES", "CATEGORY_FORUMS"]
            .map { Label(id: $0, name: $0, type: "system") } + [Label(id: "L1", name: "Mercury", type: "user")])
        try await s.upsertThreads([Thread(id: "T1"), Thread(id: "T2")])
        try await s.upsertMessages([Message(id: "M1", threadId: "T1"), Message(id: "M2", threadId: "T1"),
                                    Message(id: "M3", threadId: "T2")])
        return s
    }

    func testUnreadMessageCountsCountMessagesNotThreads() async throws {
        // Fails if the query counts DISTINCT threads, as unreadThreadCounts does: INBOX would read 1.
        let s = try await store()
        try await s.upsertMessageLabels([
            MessageLabel(messageId: "M1", labelId: "INBOX"), MessageLabel(messageId: "M1", labelId: "UNREAD"),
            MessageLabel(messageId: "M2", labelId: "INBOX"), MessageLabel(messageId: "M2", labelId: "UNREAD"),
            MessageLabel(messageId: "M3", labelId: "L1"), MessageLabel(messageId: "M3", labelId: "UNREAD"),
        ])

        let counts = try await s.unreadMessageCounts(accounts: [Account.migratedID])

        XCTAssertEqual(counts["INBOX"], 2, "two unread messages of one thread count twice")
        XCTAssertEqual(counts["L1"], 1)
        XCTAssertNil(counts["UNREAD"], "the pseudo-label is not a mailbox")
    }

    func testUnreadMessageCountsNeedTheLabelAndUnreadOnTheSameMessage() async throws {
        // Fails if UNREAD is matched anywhere in the thread (the unreadThreadCounts shape filed in §10).
        let s = try await store()
        try await s.upsertMessageLabels([MessageLabel(messageId: "M1", labelId: "INBOX"),
                                         MessageLabel(messageId: "M2", labelId: "UNREAD")])

        let counts = try await s.unreadMessageCounts(accounts: [Account.migratedID])

        XCTAssertEqual(counts["INBOX", default: 0], 0,
                       "M1 is in the Inbox but read, and the unread M2 is not in the Inbox")
    }

    func testLabelIDsForMessageAreThatMessagesOwn() async throws {
        let s = try await store()
        try await s.upsertMessageLabels([MessageLabel(messageId: "M1", labelId: "INBOX"),
                                         MessageLabel(messageId: "M2", labelId: "STARRED"),
                                         MessageLabel(messageId: "M2", labelId: "L1")])

        let m1 = try await s.labelIDs(forMessage: "M1")
        let m2 = try await s.labelIDs(forMessage: "M2")
        let m3 = try await s.labelIDs(forMessage: "M3")

        XCTAssertEqual(m1, ["INBOX"], "not the thread's union")
        XCTAssertEqual(m2, ["STARRED", "L1"])
        XCTAssertTrue(m3.isEmpty)
    }

    func testRecategorizeMessageSwapsCategoriesOnThatMessageOnly() async throws {
        // Fails if it delegates to the thread version: M2 would move too and queue its own row.
        let s = try await store()
        try await s.upsertMessageLabels([
            MessageLabel(messageId: "M1", labelId: "INBOX"), MessageLabel(messageId: "M1", labelId: "CATEGORY_SOCIAL"),
            MessageLabel(messageId: "M2", labelId: "INBOX"), MessageLabel(messageId: "M2", labelId: "CATEGORY_SOCIAL"),
        ])

        try await s.recategorize(messageID: "M1", to: .promotions)

        let m1 = try await s.labelIDs(forMessage: "M1")
        let m2 = try await s.labelIDs(forMessage: "M2")
        XCTAssertEqual(m1, ["INBOX", "CATEGORY_PROMOTIONS"])
        XCTAssertEqual(m2, ["INBOX", "CATEGORY_SOCIAL"], "the sibling keeps its category")
        let pending = try await s.pendingMutations()
        XCTAssertEqual(pending.map(\.messageId), ["M1"])
        XCTAssertEqual(pending.first?.addLabelIDs, ["CATEGORY_PROMOTIONS"])
        XCTAssertEqual(pending.first?.removeLabelIDs,
                       ["CATEGORY_PERSONAL", "CATEGORY_SOCIAL", "CATEGORY_UPDATES", "CATEGORY_FORUMS"])
    }
}
