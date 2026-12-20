import XCTest
import MailStore
@testable import FarnsworthUI

/// GRE-545: a reopened draft with attachments is fully editable once its attachments' bytes are
/// downloaded, because every write of a draft replaces Gmail's whole copy and so has to carry them.
/// When they cannot all be had, or the draft has pictures inside its text, it stays read-only (the
/// GRE-296 behaviour): a write without them would delete them.
@MainActor
final class EditAttachmentDraftTests: XCTestCase {
    typealias FakeComposing = ComposeModelTests.FakeComposing
    typealias FakeAttachmentFetch = ComposeModelTests.FakeAttachmentFetch

    /// Draft `d1` (with attachments) in thread `D`, with its body cached and, unless `metas` is empty,
    /// its attachments' metadata stored.
    private func store(metas: [Attachment] = [Attachment(id: "att-1", messageId: "d1", filename: "report.pdf",
                                                          mimeType: "application/pdf", size: 3),
                                               Attachment(id: "att-2", messageId: "d1", filename: "photo.jpg",
                                                          mimeType: "image/jpeg", size: 2)],
                       html: String? = nil) async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertLabels([Label(id: "DRAFT", name: "Drafts", type: "system")])
        try await s.upsertThreads([Thread(id: "D")])
        try await s.upsertMessages([Message(id: "d1", threadId: "D", toRecipients: "bob@y.com",
                                            subject: "Plans", hasAttachments: true)])
        try await s.upsertMessageLabels([MessageLabel(messageId: "d1", labelId: "DRAFT")])
        try await s.setBody(MessageBody(messageId: "d1", html: html, plain: "draft text"), messageID: "d1")
        for m in metas { try await s.upsertAttachment(m) }
        return s
    }

    private func bothBytes() -> FakeAttachmentFetch {
        let f = FakeAttachmentFetch()
        f.bytesByID = ["att-1": Data([1, 2, 3]), "att-2": Data([4, 5])]
        return f
    }

    func testADraftWithAttachmentsOpensEditableWithItsFiles() async throws {
        let fetch = bothBytes()
        let m = await ComposeModel(intent: .editDraft(messageID: "d1"), store: try await store(),
                                   composing: FakeComposing(), attachmentFetch: fetch)
        XCTAssertFalse(m.isReadOnlyDraft)
        XCTAssertNil(m.readOnlyDraftNotice)
        XCTAssertEqual(m.attachments.map(\.filename), ["report.pdf", "photo.jpg"])
        XCTAssertEqual(m.attachments.map(\.data), [Data([1, 2, 3]), Data([4, 5])])
        XCTAssertEqual(m.attachments.map(\.mimeType), ["application/pdf", "image/jpeg"])
        XCTAssertEqual(fetch.requested.map(\.messageID), ["d1", "d1"])
        XCTAssertFalse(m.isDirty, "loading the draft's own files is not an edit")
    }

    /// The point of it: an edit is saved WITH the files, so Gmail's copy keeps them.
    func testAnEditIsSavedWithTheDraftsAttachments() async throws {
        let composing = FakeComposing()
        let m = await ComposeModel(intent: .editDraft(messageID: "d1"), store: try await store(),
                                   composing: composing, attachmentFetch: bothBytes())
        m.body = NSAttributedString(string: "draft text, edited")
        let saved = await m.saveDraftNow()
        XCTAssertTrue(saved)
        XCTAssertEqual(composing.updatedDraft?.id, "draft-1")
        XCTAssertEqual(composing.lastUpdatedAttachments?.map(\.filename), ["report.pdf", "photo.jpg"])
        XCTAssertEqual(composing.lastUpdatedAttachments?.map(\.data), [Data([1, 2, 3]), Data([4, 5])])
    }

    /// One file that cannot be downloaded keeps the whole draft read-only, and nothing is written.
    func testAnAttachmentThatCannotBeDownloadedKeepsItReadOnly() async throws {
        let fetch = FakeAttachmentFetch()
        fetch.bytesByID = ["att-1": Data([1, 2, 3])]          // att-2 fails
        let composing = FakeComposing()
        let m = await ComposeModel(intent: .editDraft(messageID: "d1"), store: try await store(),
                                   composing: composing, attachmentFetch: fetch)
        XCTAssertTrue(m.isReadOnlyDraft)
        XCTAssertEqual(m.readOnlyDraftNotice, ComposeModel.attachmentsUnavailableNotice)
        XCTAssertTrue(m.attachments.isEmpty, "no partial set that a write could save")
        _ = await m.saveDraftNow()
        XCTAssertEqual(composing.updateDraftCallCount, 0)
        XCTAssertEqual(composing.saveDraftCallCount, 0)
    }

    /// A part Gmail gives no attachment id (an inline part) cannot be downloaded at all.
    func testAnInlinePartKeepsItReadOnly() async throws {
        let s = try await store(metas: [Attachment(id: "inline-3", messageId: "d1", filename: "logo.png",
                                                   mimeType: "image/png")])
        let m = await ComposeModel(intent: .editDraft(messageID: "d1"), store: s,
                                   composing: FakeComposing(), attachmentFetch: bothBytes())
        XCTAssertTrue(m.isReadOnlyDraft)
        XCTAssertEqual(m.readOnlyDraftNotice, ComposeModel.attachmentsUnavailableNotice)
    }

    /// A photo the text shows that cannot be had keeps the draft locked (GRE-546): opening it from its
    /// plain part and saving would delete the photo.
    func testAPhotoInTheTextThatCannotBeHadKeepsItReadOnly() async throws {
        let s = try await store(html: #"<div>draft text<img src="cid:img1@x"></div>"#)
        let m = await ComposeModel(intent: .editDraft(messageID: "d1"), store: s,
                                   composing: FakeComposing(), attachmentFetch: bothBytes())
        XCTAssertTrue(m.isReadOnlyDraft)
        XCTAssertEqual(m.readOnlyDraftNotice, ComposeModel.photosUnavailableNotice)
    }

    /// No stored record of its files: the body is downloaded again, which records them.
    func testMissingAttachmentRecordsAreFetchedWithTheBody() async throws {
        let s = try await store(metas: [])
        let body = RecordingAttachmentsBodyFetch(store: s)
        let m = await ComposeModel(intent: .editDraft(messageID: "d1"), store: s, composing: FakeComposing(),
                                   bodyFetch: body, attachmentFetch: bothBytes())
        XCTAssertEqual(body.fetched, ["d1"])
        XCTAssertFalse(m.isReadOnlyDraft)
        XCTAssertEqual(m.attachments.map(\.filename), ["report.pdf"])
    }

    /// Still no record after that: it is not known what the draft holds, so it stays read-only.
    func testNoAttachmentRecordAtAllKeepsItReadOnly() async throws {
        let m = await ComposeModel(intent: .editDraft(messageID: "d1"), store: try await store(metas: []),
                                   composing: FakeComposing(), attachmentFetch: bothBytes())
        XCTAssertTrue(m.isReadOnlyDraft)
        XCTAssertEqual(m.readOnlyDraftNotice, ComposeModel.attachmentsUnavailableNotice)
    }
}

/// A body download that, like `BodyFetcher`, records the message's attachment metadata as it goes.
final class RecordingAttachmentsBodyFetch: BodyFetching, @unchecked Sendable {
    let store: MailStore
    private(set) var fetched: [String] = []
    init(store: MailStore) { self.store = store }
    func fetchBody(messageID: String, accountId: String) async {
        fetched.append(messageID)
        try? await store.upsertAttachment(Attachment(id: "att-1", messageId: messageID, filename: "report.pdf",
                                                     mimeType: "application/pdf", size: 3))
    }
}
