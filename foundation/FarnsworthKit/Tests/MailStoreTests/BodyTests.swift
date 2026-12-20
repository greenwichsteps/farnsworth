import XCTest
@testable import MailStore

final class BodyTests: XCTestCase {
    private func store() async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertThreads([Thread(id: "T1")])
        try await s.upsertMessages([Message(id: "M1", threadId: "T1")])
        return s
    }

    func testSetAndGetBody() async throws {
        let s = try await store()
        let none = try await s.body(messageID: "M1")
        XCTAssertNil(none)
        try await s.setBody(MessageBody(messageId: "M1", html: "<p>hi</p>", plain: "hi"), messageID: "M1")
        let body = try await s.body(messageID: "M1")
        XCTAssertEqual(body?.html, "<p>hi</p>")
    }
}
