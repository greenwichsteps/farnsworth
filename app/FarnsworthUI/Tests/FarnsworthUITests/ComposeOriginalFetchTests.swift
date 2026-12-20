import XCTest
import AppKit
@testable import FarnsworthUI
import MailStore

/// Review 3-compose-send #1: a reply or forward of a message whose body was never downloaded (a row
/// right-clicked without opening it, or Forward pressed before the open's fetch landed) opened with an
/// empty quote and, for a forward, none of the original's files. `prefill` now fetches the body (which
/// also records the attachments) as `.editDraft` does, and says so when it still cannot be had.
@MainActor
final class ComposeOriginalFetchTests: XCTestCase {
    /// Stands in for `BodyFetcher`: stores the body AND the attachment rows, as the real one does.
    final class FetchingBody: BodyFetching, @unchecked Sendable {
        let store: MailStore
        private(set) var requested: [String] = []
        init(store: MailStore) { self.store = store }
        func fetchBody(messageID: String, accountId: String) async {
            requested.append(messageID)
            try? await store.setBody(MessageBody(messageId: messageID, html: nil, plain: "the original text",
                                                 accountId: accountId), messageID: messageID)
            try? await store.upsertAttachment(Attachment(id: "att-1", messageId: messageID, filename: "report.pdf",
                                                         mimeType: "application/pdf", size: 3, accountId: accountId))
        }
    }

    final class Bytes: AttachmentFetching, @unchecked Sendable {
        func fetchAttachment(messageID: String, accountId: String, attachmentID: String) async -> Data? {
            Data([1, 2, 3])
        }
    }

    /// A message synced (metadata only) but never opened: no body row, no attachment rows.
    private func unopened() async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertThreads([Thread(id: "T")])
        try await s.upsertMessages([Message(id: "m1", threadId: "T", sender: "Jane <jane@x.com>",
            toRecipients: "me@self.com", subject: "Hi", internalDate: Date(timeIntervalSince1970: 1))])
        return s
    }

    func testForwardingAnUnopenedMessageFetchesItsBodyAndFiles() async throws {
        let s = try await unopened()
        let fetch = FetchingBody(store: s)
        let m = await ComposeModel(intent: .forward(parentID: "m1"), store: s,
                                   composing: ComposeModelTests.FakeComposing(), bodyFetch: fetch,
                                   attachmentFetch: Bytes())
        XCTAssertEqual(fetch.requested, ["m1"])
        XCTAssertTrue(m.body.string.contains("the original text"))
        XCTAssertEqual(m.attachments.map(\.filename), ["report.pdf"])
        XCTAssertNil(m.originalUnavailableNotice)
    }

    func testReplyingToAnUnopenedMessageQuotesIt() async throws {
        let s = try await unopened()
        let fetch = FetchingBody(store: s)
        let m = await ComposeModel(intent: .reply(parentID: "m1"), store: s,
                                   composing: ComposeModelTests.FakeComposing(), bodyFetch: fetch)
        XCTAssertTrue(m.body.string.contains("the original text"))
        XCTAssertNil(m.originalUnavailableNotice)
    }

    func testAStoredBodyIsNotFetchedAgain() async throws {
        let s = try await unopened()
        try await s.setBody(MessageBody(messageId: "m1", html: nil, plain: "already here"), messageID: "m1")
        let fetch = FetchingBody(store: s)
        let m = await ComposeModel(intent: .forward(parentID: "m1"), store: s,
                                   composing: ComposeModelTests.FakeComposing(), bodyFetch: fetch)
        XCTAssertEqual(fetch.requested, [])
        XCTAssertTrue(m.body.string.contains("already here"))
    }

    /// Offline (or Gmail refused): the window says the original is missing instead of opening a
    /// forward that silently carries none of it.
    func testAForwardWhoseOriginalCannotBeHadSaysSo() async throws {
        let s = try await unopened()
        let m = await ComposeModel(intent: .forward(parentID: "m1"), store: s,
                                   composing: ComposeModelTests.FakeComposing(), bodyFetch: NoBodyFetch())
        XCTAssertEqual(m.originalUnavailableNotice, ComposeModel.forwardOriginalUnavailableNotice)
    }

    func testAReplyWhoseOriginalCannotBeHadSaysSo() async throws {
        let s = try await unopened()
        let m = await ComposeModel(intent: .reply(parentID: "m1"), store: s,
                                   composing: ComposeModelTests.FakeComposing(), bodyFetch: NoBodyFetch())
        XCTAssertEqual(m.originalUnavailableNotice, ComposeModel.replyOriginalUnavailableNotice)
    }
}
