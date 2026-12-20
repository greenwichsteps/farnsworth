import XCTest
import MailStore
@testable import FarnsworthUI

/// GRE-547: a reply can take the original's files on request (Apple Mail's Include Attachments).
@MainActor
final class IncludeOriginalAttachmentsTests: XCTestCase {
    typealias FakeComposing = ComposeModelTests.FakeComposing
    typealias FakeAttachmentFetch = ComposeModelTests.FakeAttachmentFetch

    private func store(files: [Attachment]) async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertThreads([Thread(id: "T")])
        try await s.upsertMessages([Message(id: "m1", threadId: "T", sender: "Jane <jane@x.com>",
            toRecipients: "me@self.com", subject: "Hi", internalDate: Date(timeIntervalSince1970: 1))])
        try await s.setBody(MessageBody(messageId: "m1", html: nil, plain: "original"), messageID: "m1")
        for f in files { try await s.upsertAttachment(f) }
        return s
    }
    private let pdf = Attachment(id: "att-1", messageId: "m1", filename: "plan.pdf", mimeType: "application/pdf", size: 3)

    func testAReplyOffersAndIncludesTheOriginalsFiles() async throws {
        let fetch = FakeAttachmentFetch()
        fetch.bytesByID = ["att-1": Data([1, 2, 3])]
        let m = await ComposeModel(intent: .reply(parentID: "m1"), store: try await store(files: [pdf]),
                                   composing: FakeComposing(), attachmentFetch: fetch)
        XCTAssertTrue(m.attachments.isEmpty, "a reply does not carry them by default")
        XCTAssertTrue(m.canIncludeOriginalAttachments)
        await m.includeOriginalAttachments()
        XCTAssertEqual(m.attachments.map(\.filename), ["plan.pdf"])
        XCTAssertEqual(m.attachments.first?.data, Data([1, 2, 3]))
        XCTAssertFalse(m.canIncludeOriginalAttachments, "offered once")
        XCTAssertTrue(m.isDirty)
        XCTAssertEqual(m.scheduledAutosaveDelay, m.attachmentAutosaveDelay, "an attach, so it autosaves")
        m.autosaveTask?.cancel()
    }

    func testNotOfferedWhenTheOriginalHasNoFilesItCanDownload() async throws {
        let inline = Attachment(id: "inline-0", messageId: "m1", filename: "logo.png", mimeType: "image/png")
        let m = await ComposeModel(intent: .reply(parentID: "m1"), store: try await store(files: [inline]),
                                   composing: FakeComposing())
        XCTAssertFalse(m.canIncludeOriginalAttachments)
    }

    /// A forward already carries them, so it never offers them again.
    func testAForwardDoesNotOfferThem() async throws {
        let fetch = FakeAttachmentFetch()
        fetch.bytesByID = ["att-1": Data([1])]
        let m = await ComposeModel(intent: .forward(parentID: "m1"), store: try await store(files: [pdf]),
                                   composing: FakeComposing(), attachmentFetch: fetch)
        XCTAssertEqual(m.attachments.count, 1)
        XCTAssertFalse(m.canIncludeOriginalAttachments)
    }

    /// A download that fails leaves the offer up, to try again.
    func testAFailedDownloadKeepsTheOffer() async throws {
        let m = await ComposeModel(intent: .reply(parentID: "m1"), store: try await store(files: [pdf]),
                                   composing: FakeComposing(), attachmentFetch: FakeAttachmentFetch())
        await m.includeOriginalAttachments()
        XCTAssertTrue(m.attachments.isEmpty)
        XCTAssertTrue(m.canIncludeOriginalAttachments)
    }
}
