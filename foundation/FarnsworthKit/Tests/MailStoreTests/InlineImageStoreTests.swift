import XCTest
import GRDB
@testable import MailStore

/// Embedded `cid:` images saved at body-fetch time (GRE-188 §5.2, §5.3).
final class InlineImageStoreTests: XCTestCase {
    private func store() async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertThreads([Thread(id: "T1")])
        try await s.upsertMessages([Message(id: "M1", threadId: "T1"), Message(id: "M2", threadId: "T1")])
        return s
    }

    func testTheMigrationsAddBothTablesAndTheCheckedColumn() async throws {
        let s = try MailStore()
        let (inlineImage, trustedSender, bodyColumns) = try await s.dbWriter.read { db in
            (try db.tableExists("inline_image"), try db.tableExists("image_trusted_sender"),
             try db.columns(in: "message_body").map(\.name))
        }
        XCTAssertTrue(inlineImage)
        XCTAssertTrue(trustedSender)
        XCTAssertTrue(bodyColumns.contains("inlineImagesCheckedAt"))
    }

    func testInlineImagesForAMessageAreKeyedByContentID() async throws {
        let s = try await store()
        try await s.upsertInlineImage(InlineImage(messageId: "M1", contentId: "logo", mimeType: "image/png",
                                                  filePath: "/tmp/a"))
        try await s.upsertInlineImage(InlineImage(messageId: "M1", contentId: "dot", mimeType: "image/gif",
                                                  filePath: "/tmp/b"))
        try await s.upsertInlineImage(InlineImage(messageId: "M2", contentId: "logo", mimeType: "image/png",
                                                  filePath: "/tmp/c"))

        let images = try await s.inlineImages(forMessage: "M1")

        XCTAssertEqual(Set(images.keys), ["logo", "dot"], "M2's image is not M1's")
        XCTAssertEqual(images["logo"]?.mimeType, "image/png")
        XCTAssertEqual(images["dot"]?.fileURL, URL(fileURLWithPath: "/tmp/b"))
    }

    func testSavingTheSameContentIDAgainReplacesTheRow() async throws {
        let s = try await store()
        try await s.upsertInlineImage(InlineImage(messageId: "M1", contentId: "logo", mimeType: "image/png",
                                                  filePath: "/tmp/old"))
        try await s.upsertInlineImage(InlineImage(messageId: "M1", contentId: "logo", mimeType: "image/jpeg",
                                                  filePath: "/tmp/new"))
        let images = try await s.inlineImages(forMessage: "M1")
        XCTAssertEqual(images.count, 1)
        XCTAssertEqual(images["logo"]?.filePath, "/tmp/new")
        XCTAssertEqual(images["logo"]?.mimeType, "image/jpeg")
    }

    func testDeletingTheMessageDeletesItsInlineImageRows() async throws {
        let s = try await store()
        try await s.upsertInlineImage(InlineImage(messageId: "M1", contentId: "logo", mimeType: "image/png",
                                                  filePath: "/tmp/a"))
        try await s.deleteMessages(ids: ["M1"])
        let images = try await s.inlineImages(forMessage: "M1")
        XCTAssertTrue(images.isEmpty)
    }

    func testTheCheckedTimeRoundTripsAndDefaultsToNil() async throws {
        let s = try await store()
        try await s.setBody(MessageBody(messageId: "M1", html: "<p>old</p>"), messageID: "M1")
        try await s.setBody(MessageBody(messageId: "M2", html: "<p>new</p>",
                                        inlineImagesCheckedAt: Date(timeIntervalSince1970: 100)), messageID: "M2")
        let old = try await s.body(messageID: "M1")
        let new = try await s.body(messageID: "M2")
        XCTAssertNil(old?.inlineImagesCheckedAt)
        XCTAssertEqual(new?.inlineImagesCheckedAt, Date(timeIntervalSince1970: 100))
    }

    /// The store half of the catch-up rule (§5.2). Fails if a checked body still asks for a fetch, which
    /// would refetch a quoted reply with an unmatched `cid:` on every open.
    func testNeedsInlineImageFetchOnlyForAnUncheckedBodyThatEmbedsCID() {
        let checked = Date(timeIntervalSince1970: 1)
        XCTAssertTrue(MessageBody(messageId: "m", html: "<img src=\"cid:logo\">").needsInlineImageFetch)
        XCTAssertTrue(MessageBody(messageId: "m", html: "<IMG SRC=CID:logo>").needsInlineImageFetch)
        XCTAssertFalse(MessageBody(messageId: "m", html: "<img src=\"cid:logo\">",
                                   inlineImagesCheckedAt: checked).needsInlineImageFetch)
        XCTAssertFalse(MessageBody(messageId: "m", html: "<p>no images</p>").needsInlineImageFetch)
        XCTAssertFalse(MessageBody(messageId: "m", html: nil, plain: "cid: in plain text").needsInlineImageFetch)
    }
}
