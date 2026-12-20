import XCTest
import MailStore
@testable import FarnsworthUI

/// GRE-546: a reopened draft with photos inside its text opens with them in place, editable, and every
/// write keeps them. Apple Mail's autosaved draft is the case that found it: words, a photo, words.
@MainActor
final class ReopenDraftPhotosTests: XCTestCase {
    override func setUp() { PhotoOriginals.directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString) }

    typealias FakeComposing = ComposeModelTests.FakeComposing
    typealias FakeAttachmentFetch = ComposeModelTests.FakeAttachmentFetch

    static let html = #"<div>Test test</div><div><img src="cid:ii_photo1" width="640"></div><div>Test test</div>"#
    let photoBytes = TestImages.data(64, 48, type: .jpeg)

    /// Draft `d1` with `html`, its photo saved on disk under `ii_photo1` unless `photoOnDisk` is false,
    /// and, when `recordedAsFile`, the photo also recorded as an attachment (as Gmail lists a named
    /// inline part).
    private func store(photoOnDisk: Bool = true, hasAttachments: Bool = true,
                       recordedAsFile: Bool = true) async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertLabels([Label(id: "DRAFT", name: "Drafts", type: "system")])
        try await s.upsertThreads([Thread(id: "D")])
        try await s.upsertMessages([Message(id: "d1", threadId: "D", toRecipients: "bob@y.com",
                                            subject: "Plans", hasAttachments: hasAttachments)])
        try await s.upsertMessageLabels([MessageLabel(messageId: "d1", labelId: "DRAFT")])
        try await s.setBody(MessageBody(messageId: "d1", html: Self.html, plain: "Test test\n\nTest test"),
                            messageID: "d1")
        if photoOnDisk { try await Self.savePhoto(s, photoBytes) }
        if recordedAsFile {
            try await s.upsertAttachment(Attachment(id: "att-photo", messageId: "d1", filename: "IMG_1.jpeg",
                                                    mimeType: "image/jpeg", size: photoBytes.count))
        }
        return s
    }

    private static func savePhoto(_ s: MailStore, _ bytes: Data) async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).jpg")
        try bytes.write(to: file)
        try await s.upsertInlineImage(InlineImage(messageId: "d1", contentId: "ii_photo1", mimeType: "image/jpeg",
                                                  filePath: file.path))
    }

    private func fetch() -> FakeAttachmentFetch {
        let f = FakeAttachmentFetch()
        f.bytesByID = ["att-photo": photoBytes]
        return f
    }

    private func open(_ s: MailStore, _ composing: FakeComposing = FakeComposing(),
                      bodyFetch: any BodyFetching = NoBodyFetch()) async -> ComposeModel {
        await ComposeModel(intent: .editDraft(messageID: "d1"), store: s, composing: composing,
                           bodyFetch: bodyFetch, attachmentFetch: fetch())
    }

    func testTheDraftOpensWithItsPhotoInPlace() async throws {
        let m = await open(try await store())
        XCTAssertFalse(m.isReadOnlyDraft, m.readOnlyDraftNotice ?? "")
        XCTAssertEqual(m.body.string, "Test test\n\u{FFFC}\nTest test")
        let photos = RichTextHTML.inlineImages(in: m.body)
        XCTAssertEqual(photos.map(\.contentID), ["ii_photo1"], "its own Content-ID kept")
        XCTAssertEqual(photos.first?.data, photoBytes, "Actual Size: the very bytes")
        XCTAssertTrue(m.attachments.isEmpty, "the photo is in the text, not again as a file below it")
        XCTAssertFalse(m.isDirty)
    }

    /// The point of it: an edit is saved with the photo, where it was.
    func testAnEditIsSavedWithThePhotoInPlace() async throws {
        let composing = FakeComposing()
        let m = await open(try await store(), composing)
        let edited = NSMutableAttributedString(attributedString: m.body)
        edited.append(NSAttributedString(string: "\nmore"))
        m.body = edited
        _ = await m.saveDraftNow()
        XCTAssertEqual(composing.lastUpdatedAttachments?.map(\.contentID), ["ii_photo1"])
        XCTAssertEqual(composing.lastUpdatedAttachments?.map(\.data), [photoBytes])
    }

    /// A draft holding only photos is not flagged as having attachments (a related part is not a
    /// mixed one), and before this it opened from its plain part, so the first save deleted them.
    func testAPhotoOnlyDraftOpensWithItsPhotoToo() async throws {
        let m = await open(try await store(hasAttachments: false, recordedAsFile: false))
        XCTAssertFalse(m.isReadOnlyDraft)
        XCTAssertEqual(RichTextHTML.inlineImages(in: m.body).map(\.contentID), ["ii_photo1"])
    }

    /// Not on disk yet: the body is downloaded again, which saves it.
    func testAMissingPhotoIsDownloadedWithTheBody() async throws {
        let s = try await store(photoOnDisk: false)
        let bytes = photoBytes
        let body = PhotoSavingBodyFetch { try? await Self.savePhoto(s, bytes) }
        let m = await open(s, bodyFetch: body)
        XCTAssertEqual(body.count, 1)
        XCTAssertFalse(m.isReadOnlyDraft)
        XCTAssertEqual(RichTextHTML.inlineImages(in: m.body).count, 1)
    }

    func testAPhotoThatCannotBeHadLocksTheDraft() async throws {
        let composing = FakeComposing()
        let m = await open(try await store(photoOnDisk: false), composing)
        XCTAssertTrue(m.isReadOnlyDraft)
        XCTAssertEqual(m.readOnlyDraftNotice, ComposeModel.photosUnavailableNotice)
        _ = await m.saveDraftNow()
        XCTAssertEqual(composing.updateDraftCallCount + composing.saveDraftCallCount, 0)
    }

    /// The same picture inside the text AND attached below it: two parts with the same bytes. Known by
    /// bytes alone, both were taken for the photo and the file was dropped from every later write
    /// (review of the 2026-11-03 merge).
    func testAFileWithThePhotosBytesIsStillAFile() async throws {
        let s = try await store()
        try await s.upsertAttachment(Attachment(id: "att-file", messageId: "d1", filename: "same-picture.jpg",
                                                mimeType: "image/jpeg", size: photoBytes.count))
        let f = fetch()
        f.bytesByID["att-file"] = photoBytes
        let composing = FakeComposing()
        let m = await ComposeModel(intent: .editDraft(messageID: "d1"), store: s, composing: composing,
                                   bodyFetch: NoBodyFetch(), attachmentFetch: f)
        XCTAssertFalse(m.isReadOnlyDraft, m.readOnlyDraftNotice ?? "")
        XCTAssertEqual(m.attachments.count, 1, "the file below the message")
        XCTAssertEqual(RichTextHTML.inlineImages(in: m.body).count, 1, "and the photo in the text")
        let edited = NSMutableAttributedString(attributedString: m.body)
        edited.append(NSAttributedString(string: "\nmore"))
        m.body = edited
        _ = await m.saveDraftNow()
        XCTAssertEqual(composing.lastUpdatedAttachments?.count, 2, "both written back")
    }

    /// Don't Save after an edit puts Gmail's copy back WITH its photo.
    func testDontSaveRestoresThePhoto() async throws {
        let composing = FakeComposing()
        let m = await open(try await store(), composing)
        m.body = NSAttributedString(string: "all gone")
        _ = await m.saveDraftNow()
        XCTAssertEqual(composing.lastUpdatedAttachments?.count, 0, "the edit wrote no photo")
        await m.discardChanges()
        XCTAssertEqual(composing.lastUpdatedAttachments?.map(\.contentID), ["ii_photo1"])
        XCTAssertTrue(composing.lastUpdatedHTML?.contains("cid:ii_photo1") == true,
                      "the HTML shows it in place, not only attached: \(composing.lastUpdatedHTML ?? "nil")")
        XCTAssertEqual(m.body.string, "Test test\n\u{FFFC}\nTest test", "and the editor shows it again")
    }
}

extension ReopenDraftPhotosTests {
    /// A kept original under the same Content-ID, but NOT the source of this draft's photo: the draft
    /// opens with its own bytes (security review, 2026-11-03).
    func testAnOriginalThisDraftsPhotoWasNotMadeFromIsNotUsed() async throws {
        PhotoOriginals.save(TestImages.data(4000, 3000, type: .jpeg), for: "ii_photo1")
        let m = await ComposeModel(intent: .editDraft(messageID: "d1"), store: try await store(), composing: FakeComposing(),
                                   attachmentFetch: { let f = FakeAttachmentFetch(); f.bytesByID = ["att-photo": photoBytes]; return f }())
        XCTAssertEqual(RichTextHTML.inlineImages(in: m.body).first?.data, photoBytes)
    }

    /// A draft of ours, its photo saved Small, its original kept here: it opens at Small and can be
    /// made larger again.
    func testAPhotoWhoseOriginalIsKeptCanBeMadeLargerAgain() async throws {
        PhotoOriginals.save(TestImages.data(4000, 3000, type: .jpeg), for: "ii_photo1")
        PhotoOriginals.noteSent(photoBytes, for: "ii_photo1")   // the draft's copy was made from it
        let s = try await store()   // the draft's own copy is 64 x 48
        let m = await ComposeModel(intent: .editDraft(messageID: "d1"), store: s, composing: FakeComposing(),
                                   attachmentFetch: { let f = FakeAttachmentFetch(); f.bytesByID = ["att-photo": photoBytes]; return f }())
        let photo = try XCTUnwrap(RichTextHTML.inlineImages(in: m.body).first)
        XCTAssertEqual(photo.size, .small)
        XCTAssertTrue(photo.canResize(to: .large))
        XCTAssertEqual(try XCTUnwrap(photo.resized(to: .large)).pixelWidth, 1280)
        XCTAssertTrue(m.attachments.isEmpty, "still not loaded twice, though its bytes are not the original's")
    }
}

/// A body download that runs `save` (saving the draft's photo, as `BodyFetcher` does).
final class PhotoSavingBodyFetch: BodyFetching, @unchecked Sendable {
    let save: @Sendable () async -> Void
    private(set) var count = 0
    init(_ save: @escaping @Sendable () async -> Void) { self.save = save }
    func fetchBody(messageID: String, accountId: String) async { count += 1; await save() }
}
