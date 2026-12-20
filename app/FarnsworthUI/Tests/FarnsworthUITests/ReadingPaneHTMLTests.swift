import XCTest
@testable import FarnsworthUI
import MailStore

@MainActor
final class ReadingPaneHTMLTests: XCTestCase {
    private func store(html: String?, plain: String?) async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertThreads([Thread(id: "t1")])
        try await s.upsertMessages([Message(id: "m1", threadId: "t1", sender: "a@b.com",
                                            subject: "S", internalDate: Date(timeIntervalSince1970: 1))])
        try await s.setBody(MessageBody(messageId: "m1", html: html, plain: plain), messageID: "m1")
        return s
    }

    func testSurfacesHTMLWhenPresent() async throws {
        let model = ReadingPaneModel(store: try await store(html: "<p>hi</p>", plain: "hi"))
        await model.load(.thread("t1"), accounts: [Account.migratedID])
        let msg = try XCTUnwrap(model.messages.first)
        guard case .html(let full) = msg.body else {
            return XCTFail("expected html body")
        }
        XCTAssertEqual(full, "<p>hi</p>")
    }

    func testNoHTMLForPlainOnly() async throws {
        let model = ReadingPaneModel(store: try await store(html: nil, plain: "hi"))
        await model.load(.thread("t1"), accounts: [Account.migratedID])
        guard case .plain = try XCTUnwrap(model.messages.first).body else {
            return XCTFail("expected plain body")
        }
    }
}
