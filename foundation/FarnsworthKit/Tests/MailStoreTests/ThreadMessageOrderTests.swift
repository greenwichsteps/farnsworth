import XCTest
@testable import MailStore

final class ThreadMessageOrderTests: XCTestCase {
    // GRE-296 follow-up: `messages(inThread:)` had no ORDER BY, so the conversation view and draft
    // prefill saw messages in nondeterministic rowid order. Pin oldest-first by internalDate.
    func testMessagesInThreadOrderedByInternalDate() async throws {
        let store = try MailStore()
        try await store.upsertThreads([Thread(id: "T")])
        // Insert NEWEST first so insertion/rowid order differs from date order.
        try await store.upsertMessages([
            Message(id: "m3", threadId: "T", subject: "third",  internalDate: Date(timeIntervalSince1970: 300)),
            Message(id: "m1", threadId: "T", subject: "first",  internalDate: Date(timeIntervalSince1970: 100)),
            Message(id: "m2", threadId: "T", subject: "second", internalDate: Date(timeIntervalSince1970: 200)),
        ])
        let ids = try await store.messages(inThread: "T").map(\.id)
        XCTAssertEqual(ids, ["m1", "m2", "m3"], "oldest-first by internalDate")
    }
}
