import XCTest
import GmailAPI
import MailStore
@testable import GmailSync

final class ReplyHeadersCaptureTests: XCTestCase {
    func testTheMapperKeepsTheThreeHeadersAndAbsentOnesAreEmpty() {
        let meta = GmailMessageMeta(id: "M1", threadId: "T1", payload: .init(headers: [
            .init(name: "Message-ID", value: "<m1@x>"),
            .init(name: "From", value: "a@x"),
        ]))
        let m = MessageMapper.message(meta, accountId: Account.migratedID).message
        XCTAssertEqual(m.messageIdHeader, "<m1@x>")
        XCTAssertEqual(m.referencesHeader, "")
        XCTAssertEqual(m.replyToHeader, "")
    }

    /// Review finding 2: a response with no header list is "not captured" (NULL), never "captured,
    /// all absent", which would switch off the Gmail fallback for that message for good.
    func testAResponseWithNoHeadersCapturesNothing() async throws {
        let meta = GmailMessageMeta(id: "M1", threadId: "T1", payload: nil)
        XCTAssertNil(MessageMapper.message(meta, accountId: Account.migratedID).message.messageIdHeader)

        let api = FakeGmailAPI()
        let store = try MailStore()
        try await store.upsertThreads([Thread(id: "T1")])
        try await store.upsertMessages([Message(id: "M1", threadId: "T1")])
        api.fullMessages["M1"] = GmailMessagePart(mimeType: "text/plain", body: .init(data: "aGk"))
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("RHC-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        _ = try await BodyFetcher(api: api, store: store, inlineImageDirectory: dir).fetchBody(messageID: "M1")
        let m = try await store.message(id: "M1", accountId: Account.migratedID)
        XCTAssertNil(m?.messageIdHeader)
    }

    func testHeaderNamesAreCaseInsensitive() throws {
        let h = try XCTUnwrap(ReplyHeaders(headers: [.init(name: "message-id", value: "<a@x>"),
                                       .init(name: "REFERENCES", value: "<r@x>"),
                                       .init(name: "Reply-to", value: "b@x")]))
        XCTAssertEqual(h.messageId, "<a@x>"); XCTAssertEqual(h.references, "<r@x>"); XCTAssertEqual(h.replyTo, "b@x")
    }

    /// An opened message's full download fills headers sync never captured (mail synced before this).
    func testOpeningAMessageCapturesItsHeaders() async throws {
        let api = FakeGmailAPI()
        let store = try MailStore()
        try await store.upsertThreads([Thread(id: "T1")])
        try await store.upsertMessages([Message(id: "M1", threadId: "T1")])
        api.fullMessages["M1"] = GmailMessagePart(mimeType: "text/plain", headers: [
            .init(name: "Message-ID", value: "<m1@x>"), .init(name: "Reply-To", value: "r@x"),
        ], body: .init(data: "aGk"))
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("RHC-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        _ = try await BodyFetcher(api: api, store: store, inlineImageDirectory: dir).fetchBody(messageID: "M1")
        let m = try await store.message(id: "M1", accountId: Account.migratedID)
        XCTAssertEqual(m?.messageIdHeader, "<m1@x>")
        XCTAssertEqual(m?.replyToHeader, "r@x")
        XCTAssertEqual(m?.referencesHeader, "")
    }
}
