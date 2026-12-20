import XCTest
import Foundation
import GmailAPI
import MailStore
@testable import GmailSync

final class BodyFetcherTests: XCTestCase {
    /// A fresh directory for inline image files, removed when the test ends.
    private func imageDirectory() -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("BodyFetcherTests-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    private func storeWithMessage() async throws -> MailStore {
        let store = try MailStore()
        try await store.upsertThreads([Thread(id: "T1")])
        try await store.upsertMessages([Message(id: "M1", threadId: "T1")])
        return store
    }

    private func htmlPart(_ html: String) -> GmailMessagePart {
        GmailMessagePart(mimeType: "text/html",
                         headers: [.init(name: "Content-Type", value: "text/html; charset=utf-8")],
                         body: .init(data: b64url(Data(html.utf8))))   // b64url helper defined in ReceivedMIMETests
    }

    private func imagePart(_ mime: String, contentID: String, attachmentId: String? = nil, data: Data? = nil,
                           size: Int? = nil) -> GmailMessagePart {
        GmailMessagePart(partId: "2", mimeType: mime, filename: attachmentId == nil ? nil : "image",
                         headers: [.init(name: "Content-ID", value: "<\(contentID)>")],
                         body: .init(attachmentId: attachmentId, size: size, data: data.map(b64url)))
    }

    /// The names of whatever files (if any) exist in `dir`. Never throws: a directory `saveInlineImages`
    /// had no reason to create does not exist at all, which is itself the "no file was written" case.
    private func filesIn(_ dir: URL) -> [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
    }

    /// A second download of the same message under new attachment ids (Gmail may change them per
    /// `messages.get`) replaces the rows; it used to add to them, and a reopened draft wrote each file
    /// back twice (review of the 2026-11-03 merge).
    func testASecondDownloadReplacesTheAttachmentRows() async throws {
        let store = try await storeWithMessage()
        let api = FakeGmailAPI()
        func message(_ id: String) -> GmailMessagePart {
            GmailMessagePart(mimeType: "multipart/mixed", parts: [
                GmailMessagePart(mimeType: "text/plain", body: .init(data: b64url(Data("hello".utf8)))),
                GmailMessagePart(partId: "2", mimeType: "application/pdf", filename: "f.pdf",
                                 body: .init(attachmentId: id, size: 42)),
            ])
        }
        let fetcher = BodyFetcher(api: api, store: store, inlineImageDirectory: imageDirectory())
        api.fullMessages["M1"] = message("att-first")
        _ = try await fetcher.fetchBody(messageID: "M1")
        api.fullMessages["M1"] = message("att-second")
        _ = try await fetcher.fetchBody(messageID: "M1")
        let atts = try await store.attachments(forMessage: "M1")
        XCTAssertEqual(atts.map(\.id), ["att-second"])
    }

    func testFetchStoresBodyAttachmentsAndFlag() async throws {
        let store = try await storeWithMessage()

        let api = FakeGmailAPI()
        api.fullMessages["M1"] = GmailMessagePart(mimeType: "multipart/mixed", parts: [
            GmailMessagePart(mimeType: "text/plain",
                headers: [.init(name: "Content-Type", value: "text/plain; charset=utf-8")],
                body: .init(data: b64url(Data("hello".utf8)))),
            GmailMessagePart(partId: "2", mimeType: "application/pdf", filename: "f.pdf",
                body: .init(attachmentId: "att1", size: 42)),
        ])

        let parsed = try await BodyFetcher(api: api, store: store, inlineImageDirectory: imageDirectory())
            .fetchBody(messageID: "M1")
        XCTAssertEqual(parsed.plain, "hello")

        let body = try await store.body(messageID: "M1")
        XCTAssertEqual(body?.plain, "hello")
        let atts = try await store.attachments(forMessage: "M1")
        XCTAssertEqual(atts.map(\.id), ["att1"])
        XCTAssertEqual(atts.first?.filename, "f.pdf")
        let msg = try await store.message(id: "M1")
        XCTAssertEqual(msg?.hasAttachments, true)
    }

    /// GRE-188 §5.2: both forms end as a file plus a row, and only the `attachmentId` form costs a call.
    /// Fails if either form is skipped, or if the body is not marked checked.
    func testSavesInlineImagesFromBothFormsAndMarksTheBodyChecked() async throws {
        let store = try await storeWithMessage()
        let api = FakeGmailAPI()
        api.fullMessages["M1"] = GmailMessagePart(mimeType: "multipart/related", parts: [
            htmlPart("<img src=\"cid:logo\"><img src=\"cid:dot\">"),
            imagePart("image/png", contentID: "logo", attachmentId: "attLogo", size: 7),
            imagePart("image/gif", contentID: "dot", data: Data("GIF89a".utf8), size: 6),
        ])
        api.attachmentBodies["attLogo"] = GmailMessagePart.PartBody(attachmentId: "attLogo", size: 7,
                                                                    data: b64url(Data("PNGDATA".utf8)))

        try await BodyFetcher(api: api, store: store, inlineImageDirectory: imageDirectory())
            .fetchBody(messageID: "M1")

        let images = try await store.inlineImages(forMessage: "M1")
        XCTAssertEqual(Set(images.keys), ["logo", "dot"])
        XCTAssertEqual(images["logo"]?.mimeType, "image/png")
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(images["logo"]).fileURL), Data("PNGDATA".utf8))
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(images["dot"]).fileURL), Data("GIF89a".utf8))
        XCTAssertEqual(api.getAttachmentCalls.map(\.attachmentId), ["attLogo"], "the body.data form needs no call")
        let body = try await store.body(messageID: "M1")
        XCTAssertNotNil(body?.inlineImagesCheckedAt)
    }

    /// §5.2 size cap. Fails if a part declared over 10 MB is downloaded.
    func testAnInlineImageDeclaredOverTenMegabytesIsNeverFetched() async throws {
        XCTAssertEqual(BodyFetcher.maxInlineImageBytes, 10 * 1024 * 1024)
        let store = try await storeWithMessage()
        let api = FakeGmailAPI()
        api.fullMessages["M1"] = GmailMessagePart(mimeType: "multipart/related", parts: [
            htmlPart("<img src=\"cid:huge\">"),
            imagePart("image/png", contentID: "huge", attachmentId: "attHuge",
                      size: BodyFetcher.maxInlineImageBytes + 1),
        ])
        let dir = imageDirectory()

        try await BodyFetcher(api: api, store: store, inlineImageDirectory: dir)
            .fetchBody(messageID: "M1")

        XCTAssertTrue(api.getAttachmentCalls.isEmpty)
        let images = try await store.inlineImages(forMessage: "M1")
        XCTAssertTrue(images.isEmpty)
        XCTAssertTrue(filesIn(dir).isEmpty, "no file was written for the over-cap image")
        let body = try await store.body(messageID: "M1")
        XCTAssertNotNil(body?.inlineImagesCheckedAt, "the body itself is still saved and checked")
    }

    /// The declared size is the sender's claim. Fails if only it is checked: here it says 1 byte and the
    /// part holds 5, over a cap of 4.
    func testTheCapAppliesToTheBytesNotOnlyToTheDeclaredSize() async throws {
        let store = try await storeWithMessage()
        let api = FakeGmailAPI()
        api.fullMessages["M1"] = GmailMessagePart(mimeType: "multipart/related", parts: [
            htmlPart("<img src=\"cid:liar\">"),
            imagePart("image/gif", contentID: "liar", data: Data(count: 5), size: 1),
        ])
        let dir = imageDirectory()

        try await BodyFetcher(api: api, store: store, inlineImageDirectory: dir, maxInlineImageBytes: 4)
            .fetchBody(messageID: "M1")

        let images = try await store.inlineImages(forMessage: "M1")
        XCTAssertTrue(images.isEmpty)
        XCTAssertTrue(filesIn(dir).isEmpty, "no file was written for the over-cap image")
    }

    /// Controller ruling T3-1: an inline image the HTML never references costs a fetch and a file for
    /// nothing, which is common when a forwarded or copy-pasted message carries an inline part its
    /// visible HTML no longer points to. Fails if it is fetched or saved.
    func testAnUnreferencedInlineImageIsNeitherFetchedNorSaved() async throws {
        let store = try await storeWithMessage()
        let api = FakeGmailAPI()
        api.fullMessages["M1"] = GmailMessagePart(mimeType: "multipart/related", parts: [
            htmlPart("<img src=\"cid:logo\">"),
            imagePart("image/png", contentID: "logo", attachmentId: "attLogo", size: 7),
            imagePart("image/png", contentID: "orphan", attachmentId: "attOrphan", size: 7),
        ])
        api.attachmentBodies["attLogo"] = GmailMessagePart.PartBody(attachmentId: "attLogo", size: 7,
                                                                    data: b64url(Data("PNGDATA".utf8)))
        api.attachmentBodies["attOrphan"] = GmailMessagePart.PartBody(attachmentId: "attOrphan", size: 7,
                                                                      data: b64url(Data("ORPHAN".utf8)))
        let dir = imageDirectory()

        try await BodyFetcher(api: api, store: store, inlineImageDirectory: dir).fetchBody(messageID: "M1")

        XCTAssertEqual(api.getAttachmentCalls.map(\.attachmentId), ["attLogo"],
                       "the unreferenced image costs no call")
        let images = try await store.inlineImages(forMessage: "M1")
        XCTAssertEqual(Set(images.keys), ["logo"])
        XCTAssertEqual(filesIn(dir).count, 1, "only the referenced image's file exists")
    }

    /// §5.2: a failed image fetch is skipped and never fails the body fetch. Fails if the error escapes
    /// `fetchBody`, or if one failure also drops the other image or the body.
    func testAFailedImageFetchLeavesTheBodyFetchSuccessful() async throws {
        let store = try await storeWithMessage()
        let api = FakeGmailAPI()   // no attachmentBodies, so getAttachment throws a 404
        api.fullMessages["M1"] = GmailMessagePart(mimeType: "multipart/related", parts: [
            htmlPart("<p>hello</p><img src=\"cid:gone\"><img src=\"cid:dot\">"),
            imagePart("image/png", contentID: "gone", attachmentId: "attGone", size: 7),
            imagePart("image/gif", contentID: "dot", data: Data("GIF89a".utf8), size: 6),
        ])

        let parsed = try await BodyFetcher(api: api, store: store, inlineImageDirectory: imageDirectory())
            .fetchBody(messageID: "M1")

        XCTAssertEqual(parsed.html, "<p>hello</p><img src=\"cid:gone\"><img src=\"cid:dot\">")
        let images = try await store.inlineImages(forMessage: "M1")
        XCTAssertEqual(Set(images.keys), ["dot"])
        let body = try await store.body(messageID: "M1")
        XCTAssertNotNil(body?.inlineImagesCheckedAt, "checked, so the catch-up rule does not refetch it on every open")
    }

    /// The Content-ID is sender-controlled. Fails if it becomes the file name, which would let `../`
    /// write outside the image directory.
    func testAHostileContentIDCannotChooseWhereTheFileIsWritten() async throws {
        let store = try await storeWithMessage()
        let api = FakeGmailAPI()
        api.fullMessages["M1"] = GmailMessagePart(mimeType: "multipart/related", parts: [
            htmlPart("<img src=\"cid:../../escape.png\">"),
            imagePart("image/png", contentID: "../../escape.png", data: Data("PNG".utf8), size: 3),
        ])
        let dir = imageDirectory()

        try await BodyFetcher(api: api, store: store, inlineImageDirectory: dir).fetchBody(messageID: "M1")

        let images = try await store.inlineImages(forMessage: "M1")
        let saved = try XCTUnwrap(images["../../escape.png"])
        XCTAssertEqual(saved.fileURL.deletingLastPathComponent().path, dir.path)
        XCTAssertFalse(saved.fileURL.lastPathComponent.contains("escape"))
        XCTAssertEqual(try Data(contentsOf: saved.fileURL), Data("PNG".utf8))
    }

    // MARK: - GRE-466: a transient failure must not blank an image forever

    /// The bug. `inlineImagesCheckedAt` was stamped unconditionally, so one 500 on `attachments.get`
    /// meant the file was never written, the body was marked checked, and nothing ever looked again.
    /// That image rendered blank for the life of the install.
    func testARetryableImageFailureLeavesTheBodyUnchecked() async throws {
        let store = try await storeWithMessage()
        let api = FakeGmailAPI()
        api.fullMessages["M1"] = GmailMessagePart(mimeType: "multipart/related", parts: [
            htmlPart("<img src=\"cid:logo\">"),
            imagePart("image/png", contentID: "logo", attachmentId: "attLogo", size: 7),
        ])
        // No attachmentBodies entry would 404 (permanent). Make it a 500 instead: worth retrying.
        api.getAttachmentError = GmailError.http(status: 500, body: "transient")

        try await BodyFetcher(api: api, store: store, inlineImageDirectory: imageDirectory())
            .fetchBody(messageID: "M1")

        let body = try await store.body(messageID: "M1")
        XCTAssertNotNil(body?.html, "the body itself is still saved; only the CHECK is deferred")
        XCTAssertNil(body?.inlineImagesCheckedAt, "so the next open tries the image again")
    }

    /// The other half, and the reason this is not just "never stamp on failure". A permanent failure
    /// still stamps: leaving it unstamped would re-fetch the whole body on EVERY open of that message,
    /// forever, to fail in exactly the same way.
    func testAPermanentImageFailureStillMarksTheBodyChecked() async throws {
        let store = try await storeWithMessage()
        let api = FakeGmailAPI()
        api.fullMessages["M1"] = GmailMessagePart(mimeType: "multipart/related", parts: [
            htmlPart("<img src=\"cid:logo\">"),
            imagePart("image/png", contentID: "logo", attachmentId: "attLogo", size: 7),
        ])
        api.getAttachmentError = GmailError.http(status: 404, body: "gone")

        try await BodyFetcher(api: api, store: store, inlineImageDirectory: imageDirectory())
            .fetchBody(messageID: "M1")

        let body = try await store.body(messageID: "M1")
        XCTAssertNotNil(body?.inlineImagesCheckedAt, "retrying a 404 would fail the same way forever")
    }

    /// An image skipped by the size cap is not a failure: it was skipped deliberately, and a retry would
    /// skip it again. Fails if the cap is treated as something worth retrying.
    func testAnOverCapImageDoesNotDeferTheCheck() async throws {
        let store = try await storeWithMessage()
        let api = FakeGmailAPI()
        api.fullMessages["M1"] = GmailMessagePart(mimeType: "multipart/related", parts: [
            htmlPart("<img src=\"cid:logo\">"),
            imagePart("image/png", contentID: "logo", attachmentId: "attLogo", size: 99_000_000),
        ])

        try await BodyFetcher(api: api, store: store, inlineImageDirectory: imageDirectory())
            .fetchBody(messageID: "M1")

        let body = try await store.body(messageID: "M1")
        XCTAssertNotNil(body?.inlineImagesCheckedAt)
    }

    // MARK: GRE-382 invitations

    private let requestICS = "BEGIN:VCALENDAR\r\nMETHOD:REQUEST\r\nBEGIN:VEVENT\r\nUID:u1\r\nSEQUENCE:3\r\n"
        + "DTSTART:20261110T100000Z\r\nSUMMARY:Standup\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n"

    private func text(_ mime: String, _ s: String) -> GmailMessagePart {
        GmailMessagePart(mimeType: mime, body: .init(data: b64url(Data(s.utf8))))
    }

    func testAFetchStoresTheInviteWithItsUIDAndSequence() async throws {
        let store = try await storeWithMessage()
        let api = FakeGmailAPI()
        api.fullMessages["M1"] = GmailMessagePart(mimeType: "multipart/alternative", parts: [
            text("text/plain", "plain words"), text("text/html", "<p>html</p>"),
            text("text/calendar; method=REQUEST", requestICS),
        ])
        _ = try await BodyFetcher(api: api, store: store, inlineImageDirectory: imageDirectory()).fetchBody(messageID: "M1")
        let body = try await store.body(messageID: "M1")
        XCTAssertEqual(body?.calendarUID, "u1")
        XCTAssertEqual(body?.calendarSequence, 3)
        XCTAssertEqual(body?.calendar, requestICS)
        XCTAssertNotNil(body?.calendarCheckedAt)
    }

    func testAnICSAttachmentIsFetchedAndAFailedFetchStoresNoInvite() async throws {
        let store = try await storeWithMessage()
        let api = FakeGmailAPI()
        api.fullMessages["M1"] = GmailMessagePart(mimeType: "multipart/mixed", parts: [
            text("text/plain", "see attached"),
            GmailMessagePart(partId: "1", mimeType: "application/ics", filename: "invite.ics",
                             body: .init(attachmentId: "ATT1", size: 900, data: nil)),
        ])
        api.attachmentBodies["ATT1"] = .init(data: b64url(Data(requestICS.utf8)))
        let fetcher = BodyFetcher(api: api, store: store, inlineImageDirectory: imageDirectory())
        _ = try await fetcher.fetchBody(messageID: "M1")
        let fetched = try await store.body(messageID: "M1")
        XCTAssertEqual(fetched?.calendarUID, "u1")

        // A failed .ics fetch (GRE-466 shape): the stored invite and its stamp stay as they were, and the
        // email itself is still stored.
        api.getAttachmentError = GmailError.http(status: 500, body: "transient")
        _ = try await fetcher.fetchBody(messageID: "M1")
        let failed = try await store.body(messageID: "M1")
        XCTAssertEqual(failed?.calendar, fetched?.calendar, "a failed .ics fetch must not erase a stored invite")
        XCTAssertEqual(failed?.calendarUID, "u1")
        XCTAssertEqual(failed?.calendarCheckedAt, fetched?.calendarCheckedAt, "the stamp stays, so it is not 'checked' now")
        XCTAssertEqual(failed?.plain, "see attached")
    }

    func testAFailedICSFetchOnABodyNeverFetchedLeavesItUnstampedSoTheCatchUpRetries() async throws {
        let store = try await storeWithMessage()
        let api = FakeGmailAPI()
        api.fullMessages["M1"] = GmailMessagePart(mimeType: "multipart/mixed", parts: [
            text("text/plain", "see attached"),
            GmailMessagePart(partId: "1", mimeType: "application/ics", filename: "invite.ics",
                             body: .init(attachmentId: "ATT1", size: 900, data: nil)),
        ])
        api.getAttachmentError = GmailError.http(status: 500, body: "transient")
        _ = try await BodyFetcher(api: api, store: store, inlineImageDirectory: imageDirectory()).fetchBody(messageID: "M1")
        let body = try await store.body(messageID: "M1")
        XCTAssertNil(body?.calendar)
        XCTAssertNil(body?.calendarCheckedAt, "a transient failure leaves the catch-up to retry")
        XCTAssertEqual(body?.plain, "see attached")
    }

    func testACancelledICSFetchIsRethrown() async throws {
        let store = try await storeWithMessage()
        let api = FakeGmailAPI()
        api.fullMessages["M1"] = GmailMessagePart(mimeType: "multipart/mixed", parts: [
            GmailMessagePart(partId: "1", mimeType: "application/ics", filename: "invite.ics",
                             body: .init(attachmentId: "ATT1", size: 900, data: nil)),
        ])
        api.getAttachmentCancels = true
        do {
            _ = try await BodyFetcher(api: api, store: store, inlineImageDirectory: imageDirectory()).fetchBody(messageID: "M1")
            XCTFail("a cancelled fetch must not be swallowed")
        } catch is CancellationError {}
    }

    func testAnOversizedInviteIsNotStoredButIsStillChecked() async throws {
        let store = try await storeWithMessage()
        let api = FakeGmailAPI()
        let big = requestICS + String(repeating: "X", count: ICSParser.maxInput)
        api.fullMessages["M1"] = GmailMessagePart(mimeType: "multipart/alternative", parts: [
            text("text/plain", "hi"), text("text/calendar", big),
        ])
        _ = try await BodyFetcher(api: api, store: store, inlineImageDirectory: imageDirectory()).fetchBody(messageID: "M1")
        let body = try await store.body(messageID: "M1")
        XCTAssertNil(body?.calendar)
        XCTAssertNil(body?.calendarUID)
        XCTAssertNotNil(body?.calendarCheckedAt)
    }
}
