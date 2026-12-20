import XCTest
import GmailAPI
import MailStore
@testable import GmailSync

/// GRE-574: sync keeps List-Unsubscribe and List-Unsubscribe-Post, which the metadata batch already
/// downloads (it asks for every header), and an opened message fills them for mail synced before.
final class ListUnsubscribeCaptureTests: XCTestCase {
    func testTheMapperKeepsBothAndAbsentIsEmpty() {
        let meta = GmailMessageMeta(id: "M1", threadId: "T1", payload: .init(headers: [
            .init(name: "List-Unsubscribe", value: "<mailto:u@list.example>, <https://list.example/u>"),
            .init(name: "From", value: "a@x"),
        ]))
        let m = MessageMapper.message(meta, accountId: Account.migratedID).message
        XCTAssertEqual(m.listUnsubscribeHeader, "<mailto:u@list.example>, <https://list.example/u>")
        XCTAssertEqual(m.listUnsubscribePostHeader, "")

        let plain = GmailMessageMeta(id: "M2", threadId: "T1", payload: .init(headers: [.init(name: "From", value: "a@x")]))
        let p = MessageMapper.message(plain, accountId: Account.migratedID).message
        XCTAssertEqual(p.listUnsubscribeHeader, "", "captured, and the message has none")
    }

    func testHeaderNamesAreCaseInsensitive() throws {
        let h = try XCTUnwrap(UnsubscribeHeaders(headers: [
            .init(name: "list-unsubscribe", value: "<https://x>"),
            .init(name: "LIST-UNSUBSCRIBE-POST", value: "List-Unsubscribe=One-Click"),
        ]))
        XCTAssertEqual(h.listUnsubscribe, "<https://x>")
        XCTAssertEqual(h.post, "List-Unsubscribe=One-Click")
    }

    /// A response with no header list is "not captured" (NULL), never "captured, absent".
    func testAResponseWithNoHeadersCapturesNothing() async throws {
        let meta = GmailMessageMeta(id: "M1", threadId: "T1", payload: nil)
        XCTAssertNil(MessageMapper.message(meta, accountId: Account.migratedID).message.listUnsubscribeHeader)

        let api = FakeGmailAPI()
        let store = try MailStore()
        try await store.upsertThreads([Thread(id: "T1")])
        try await store.upsertMessages([Message(id: "M1", threadId: "T1")])
        api.fullMessages["M1"] = GmailMessagePart(mimeType: "text/plain", body: .init(data: "aGk"))
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("LUC-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        _ = try await BodyFetcher(api: api, store: store, inlineImageDirectory: dir).fetchBody(messageID: "M1")
        let m = try await store.message(id: "M1", accountId: Account.migratedID)
        XCTAssertNil(m?.listUnsubscribeHeader)
    }

    /// An opened message's full download fills the pair sync never captured, in ITS account only.
    func testOpeningAMessageCapturesThemInItsOwnAccount() async throws {
        let api = FakeGmailAPI()
        let store = try MailStore()
        try await store.upsertAccount(Account(id: "second", email: "b@x", sortIndex: 1))
        try await store.upsertThreads([Thread(id: "T1"), Thread(id: "T1", accountId: "second")])
        try await store.upsertMessages([Message(id: "M1", threadId: "T1"),
                                        Message(id: "M1", threadId: "T1", accountId: "second")])
        api.fullMessages["M1"] = GmailMessagePart(mimeType: "text/plain", headers: [
            .init(name: "List-Unsubscribe", value: "<https://list.example/u>"),
            .init(name: "List-Unsubscribe-Post", value: "List-Unsubscribe=One-Click"),
        ], body: .init(data: "aGk"))
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("LUC-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        _ = try await BodyFetcher(api: api, store: store, inlineImageDirectory: dir, accountId: "second")
            .fetchBody(messageID: "M1")
        let b = try await store.message(id: "M1", accountId: "second")
        let a = try await store.message(id: "M1", accountId: Account.migratedID)
        XCTAssertEqual(b?.listUnsubscribeHeader, "<https://list.example/u>")
        XCTAssertEqual(b?.listUnsubscribePostHeader, "List-Unsubscribe=One-Click")
        XCTAssertNil(a?.listUnsubscribeHeader, "the other account's message with the same id was written")
    }
}
