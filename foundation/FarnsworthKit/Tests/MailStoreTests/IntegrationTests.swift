import XCTest
import GRDB
@testable import MailStore

final class IntegrationTests: XCTestCase {
    func testEndToEndAcrossAllEntities() async throws {
        let store = try MailStore()
        try await store.upsertLabels([Label(id: "INBOX", name: "Inbox", type: "system")])
        try await store.upsertThreads([Thread(id: "T1", snippet: "s")])
        try await store.upsertMessages([Message(id: "M1", threadId: "T1", subject: "Hi", hasAttachments: true)])
        try await store.upsertMessageLabels([MessageLabel(messageId: "M1", labelId: "INBOX")])
        try await store.setBody(MessageBody(messageId: "M1", plain: "body"), messageID: "M1")
        try await store.upsertAttachment(Attachment(id: "A1", messageId: "M1", filename: "x.pdf"))
        try await store.setSyncState(SyncState(historyId: "42"))

        let inbox = try await store.messages(withLabel: "INBOX")
        XCTAssertEqual(inbox.map(\.id), ["M1"])
        let body = try await store.body(messageID: "M1")
        XCTAssertEqual(body?.plain, "body")
        let atts = try await store.attachments(forMessage: "M1")
        XCTAssertEqual(atts.count, 1)
        let sync = try await store.syncState()
        XCTAssertEqual(sync?.historyId, "42")
    }

    func testWALPoolHandlesConcurrentAccess() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("mailstore-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: url) }
        let store = try MailStore.onDisk(at: url, queue: .ephemeral())
        try await store.upsertLabels([Label(id: "INBOX", name: "Inbox", type: "system")])

        // Concurrent write + read against the WAL pool must both complete without error.
        async let w: Void = store.upsertLabels([Label(id: "WORK", name: "Work", type: "user")])
        async let r: [Label] = store.allLabels(accounts: [Account.migratedID])
        _ = try await (w, r)

        let final = try await store.allLabels(accounts: [Account.migratedID])
        XCTAssertEqual(final.count, 2)
    }
}
