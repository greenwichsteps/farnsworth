import XCTest
@testable import MailStore

final class MessageTests: XCTestCase {
    private func seededStore() async throws -> MailStore {
        let store = try MailStore()
        try await store.upsertThreads([Thread(id: "T1", snippet: "hello")])
        try await store.upsertMessages([
            Message(id: "M1", threadId: "T1", subject: "First"),
            Message(id: "M2", threadId: "T1", subject: "Second"),
        ])
        return store
    }

    func testFetchMessageById() async throws {
        let store = try await seededStore()
        let m = try await store.message(id: "M1")
        XCTAssertEqual(m?.subject, "First")
    }

    func testMessagesInThread() async throws {
        let store = try await seededStore()
        let msgs = try await store.messages(inThread: "T1")
        XCTAssertEqual(msgs.map(\.id).sorted(), ["M1", "M2"])
    }

    func testFetchThread() async throws {
        let store = try await seededStore()
        let t = try await store.thread(id: "T1")
        XCTAssertEqual(t?.snippet, "hello")
    }
}
