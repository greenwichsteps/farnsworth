import XCTest
@testable import MailStore

final class LabelReplaceTests: XCTestCase {
    func testReplaceDeletesStaleAndInsertsNew() async throws {
        let s = try MailStore()
        try await s.upsertLabels([Label(id: "INBOX", name: "Inbox", type: "system"),
                                  Label(id: "UNREAD", name: "Unread", type: "system")])
        try await s.upsertThreads([Thread(id: "T")])
        try await s.upsertMessages([Message(id: "M", threadId: "T")])
        try await s.upsertMessageLabels([MessageLabel(messageId: "M", labelId: "INBOX"),
                                         MessageLabel(messageId: "M", labelId: "UNREAD")])
        // Server now reports only UNREAD for M (INBOX was archived away).
        try await s.replaceMessageLabels(forMessageIDs: ["M"],
                                         with: [MessageLabel(messageId: "M", labelId: "UNREAD")])
        let inbox = try await s.threadSummaries(inLabel: "INBOX", accounts: [Account.migratedID])
        XCTAssertTrue(inbox.isEmpty)                       // INBOX row deleted
        let unread = try await s.threadSummaries(inLabel: "UNREAD", accounts: [Account.migratedID])
        XCTAssertEqual(unread.count, 1)                    // UNREAD preserved
    }

    func testReplaceOnlyTouchesNamedMessages() async throws {
        let s = try MailStore()
        try await s.upsertLabels([Label(id: "INBOX", name: "Inbox", type: "system")])
        try await s.upsertThreads([Thread(id: "T")])
        try await s.upsertMessages([Message(id: "M", threadId: "T"), Message(id: "N", threadId: "T")])
        try await s.upsertMessageLabels([MessageLabel(messageId: "M", labelId: "INBOX"),
                                         MessageLabel(messageId: "N", labelId: "INBOX")])
        try await s.replaceMessageLabels(forMessageIDs: ["M"], with: [])   // clear M only
        // N still has INBOX, so the thread is still in INBOX.
        let inbox = try await s.threadSummaries(inLabel: "INBOX", accounts: [Account.migratedID])
        XCTAssertEqual(inbox.count, 1)
    }

    func testPendingMutationMessageIDs() async throws {
        let s = try MailStore()
        try await s.upsertThreads([Thread(id: "T")])
        try await s.upsertMessages([Message(id: "M", threadId: "T")])
        try await s.applyLabelChange(messageID: "M", add: [], remove: ["INBOX"])  // enqueues one
        let ids = try await s.pendingMutationMessageIDs()
        XCTAssertEqual(ids, ["M"])
    }
}
