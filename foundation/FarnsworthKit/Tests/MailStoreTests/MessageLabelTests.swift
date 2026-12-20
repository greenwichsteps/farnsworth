import XCTest
@testable import MailStore

final class MessageLabelTests: XCTestCase {
    private func seededStore() async throws -> MailStore {
        let store = try MailStore()
        try await store.upsertLabels([Label(id: "INBOX", name: "Inbox", type: "system"),
                                      Label(id: "WORK", name: "Work", type: "user")])
        try await store.upsertThreads([Thread(id: "T1")])
        try await store.upsertMessages([Message(id: "M1", threadId: "T1"),
                                        Message(id: "M2", threadId: "T1")])
        try await store.upsertMessageLabels([
            MessageLabel(messageId: "M1", labelId: "INBOX"),
            MessageLabel(messageId: "M1", labelId: "WORK"),
            MessageLabel(messageId: "M2", labelId: "INBOX"),
        ])
        return store
    }

    func testMessagesWithLabel() async throws {
        let store = try await seededStore()
        let inbox = try await store.messages(withLabel: "INBOX")
        XCTAssertEqual(inbox.map(\.id).sorted(), ["M1", "M2"])
        let work = try await store.messages(withLabel: "WORK")
        XCTAssertEqual(work.map(\.id), ["M1"])
    }

    func testDeleteMessagesCascadesAssociations() async throws {
        let store = try await seededStore()
        try await store.deleteMessages(ids: ["M1"])
        let inbox = try await store.messages(withLabel: "INBOX")
        XCTAssertEqual(inbox.map(\.id), ["M2"])
    }
}
