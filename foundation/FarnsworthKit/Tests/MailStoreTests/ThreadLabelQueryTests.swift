import XCTest
@testable import MailStore

/// The per-thread label reads behind the GRE-447 conversation view: which messages carry a label
/// (Sent chips, stars, unread dots) and which labels a thread carries at all (subject chips).
final class ThreadLabelQueryTests: XCTestCase {
    private func store() async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertLabels([Label(id: "INBOX", name: "Inbox", type: "system"),
                                  Label(id: "SENT", name: "Sent", type: "system"),
                                  Label(id: "L1", name: "Mercury", type: "user")])
        try await s.upsertThreads([Thread(id: "T1"), Thread(id: "T2")])
        try await s.upsertMessages([Message(id: "M1", threadId: "T1"),
                                    Message(id: "M2", threadId: "T1"),
                                    Message(id: "M3", threadId: "T2")])
        return s
    }

    func testMessageIDsReturnsOnlyThatThreadsMessagesCarryingTheLabel() async throws {
        let s = try await store()
        try await s.upsertMessageLabels([MessageLabel(messageId: "M1", labelId: "SENT"),
                                         MessageLabel(messageId: "M2", labelId: "INBOX"),
                                         MessageLabel(messageId: "M3", labelId: "SENT")])

        let sent = try await s.messageIDs(inThread: "T1", withLabel: "SENT")

        XCTAssertEqual(sent, ["M1"], "M2 is not sent and M3 belongs to another thread")
    }

    func testLabelIDsIsTheUnionAcrossTheThreadsMessages() async throws {
        let s = try await store()
        try await s.upsertMessageLabels([MessageLabel(messageId: "M1", labelId: "INBOX"),
                                         MessageLabel(messageId: "M2", labelId: "L1"),
                                         MessageLabel(messageId: "M3", labelId: "SENT")])

        let labels = try await s.labelIDs(inThread: "T1")

        XCTAssertEqual(labels, ["INBOX", "L1"], "SENT is on T2's message, not T1's")
    }

    func testLabelIDsIsEmptyForAThreadWhoseMessagesCarryNoLabels() async throws {
        let s = try await store()
        try await s.upsertMessageLabels([MessageLabel(messageId: "M3", labelId: "INBOX")])

        let labels = try await s.labelIDs(inThread: "T1")

        XCTAssertTrue(labels.isEmpty)
    }
}
