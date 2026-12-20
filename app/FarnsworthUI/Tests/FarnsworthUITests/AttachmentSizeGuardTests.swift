import XCTest
import AppKit
import Compose
import MailStore
@testable import FarnsworthUI

/// GRE-293: the estimate of the message AS SENT, and the one predicate every Send route reads.
@MainActor
final class AttachmentSizeGuardTests: XCTestCase {

    // MARK: - The estimate

    /// base64 at 76 characters a line, CRLF after every line, as `MIMEBuilder` writes a part.
    func testEncodedSizeIsBase64PlusALineBreakPerLine() {
        XCTAssertEqual(AttachmentSizeGuard.encodedSize(rawBytes: 0), 0)
        XCTAssertEqual(AttachmentSizeGuard.encodedSize(rawBytes: 1), 4 + 2)       // one short line
        XCTAssertEqual(AttachmentSizeGuard.encodedSize(rawBytes: 57), 76 + 2)     // exactly one full line
        XCTAssertEqual(AttachmentSizeGuard.encodedSize(rawBytes: 58), 80 + 4)     // spills onto a second
        // 19,000,000 bytes: 4 * 6,333,334 = 25,333,336 characters, on 333,334 lines.
        XCTAssertEqual(AttachmentSizeGuard.encodedSize(rawBytes: 19_000_000), 25_333_336 + 2 * 333_334)
    }

    /// The arithmetic the limit comes to (live, 2026-11-26): Gmail delivered a 26 MB file (a 35.6 MB
    /// message) and bounced 28 MB (38.3 MB), so the limit is 35,000,000 bytes of message as sent,
    /// which holds Google's stated 25 MB of files beside an ordinary text. Files grow by 4/3 * 78/76
    /// (about 1.37) on the way in, so the edge falls at about 25.5 MB of files.
    func testTwentyFiveMBOfFilesIsUnderAndTwentyFivePointSixIsOver() {
        XCTAssertEqual(AttachmentSizeGuard.gmailLimitBytes, 35_000_000)
        let one = AttachmentSizeGuard.estimatedMessageBytes(files: [(25_000_000, "a.bin")], bodyBytes: 0, headerBytes: 0)
        // 33,333,336 characters on 438,597 lines, + 512 + 3 * 5 for the part + 4,096 for the message.
        XCTAssertEqual(one, 33_333_336 + 2 * 438_597 + 512 + 15 + 4_096)
        XCTAssertFalse(AttachmentSizeGuard.exceedsGmailLimit(estimatedBytes: one))

        let two = AttachmentSizeGuard.estimatedMessageBytes(files: [(13_000_000, "a.bin"), (12_600_000, "b.bin")],
                                                            bodyBytes: 0, headerBytes: 0)
        XCTAssertTrue(AttachmentSizeGuard.exceedsGmailLimit(estimatedBytes: two), "25.6 MB of files, \(two) bytes")
    }

    /// The body and the headers count too: a file just under on its own goes over with a long text.
    func testTheBodyCounts() {
        let alone = AttachmentSizeGuard.estimatedMessageBytes(files: [(25_000_000, "a.bin")], bodyBytes: 0, headerBytes: 0)
        XCTAssertFalse(AttachmentSizeGuard.exceedsGmailLimit(estimatedBytes: alone))
        let withText = AttachmentSizeGuard.estimatedMessageBytes(files: [(25_000_000, "a.bin")], bodyBytes: 800_000, headerBytes: 0)
        XCTAssertTrue(AttachmentSizeGuard.exceedsGmailLimit(estimatedBytes: withText))
    }

    /// Close, and never under: checked against the real `MIMEBuilder` output for a message with a
    /// text, an HTML part, a photo in the text and two files, one with a long non-ASCII name.
    func testTheEstimateIsAtLeastWhatMIMEBuilderWritesAndClose() {
        let text = String(repeating: "Hello there, café. ", count: 2_000)
        let html = "<div>" + String(repeating: "Hello there, <b>café</b>. ", count: 2_000) + "</div>"
        let files: [(Data, String, String?)] = [
            (Data(repeating: 7, count: 1_234_567), "Quarterly numbers, final (2).pdf", nil),
            (Data(repeating: 9, count: 300_001), "Ünïcödé résumé ✓ with a long name for folding.docx", nil),
            (Data(repeating: 3, count: 45_678), "image.png", "photo-1@farnsworth"),
        ]
        let msg = OutgoingMessage(to: ["Someone Long <someone.long@example.com>", "b@example.com"], cc: ["c@example.com"],
                                  bcc: [], subject: "Numbers for the quarter, with café", text: text, html: html,
                                  attachments: files.map { OutgoingAttachment(filename: $0.1, mimeType: "application/octet-stream", data: $0.0, contentID: $0.2) },
                                  inReplyTo: "<abc@mail.gmail.com>", references: ["<abc@mail.gmail.com>"],
                                  from: "Lee <lee@example.com>")
        let actual = MIMEBuilder().build(msg).count
        let headerText = (msg.to + msg.cc + [msg.subject, msg.from ?? "", msg.inReplyTo ?? ""] + msg.references).joined()
        let estimate = AttachmentSizeGuard.estimatedMessageBytes(
            files: files.map { ($0.0.count, $0.1) },
            bodyBytes: text.utf8.count + html.utf8.count,
            headerBytes: headerText.utf8.count)
        XCTAssertGreaterThanOrEqual(estimate, actual, "the estimate must never be under what is sent")
        XCTAssertLessThan(estimate - actual, actual / 100 + 8_192, "and close: within 1% plus 8 KB (estimate \(estimate), actual \(actual))")
    }

    /// The words, with the files' total as the chips write it. Nil while within the limit. When the
    /// files alone are within it and the text takes the message over (fix round 1, item 4), the
    /// words say so rather than blaming the files.
    func testTheNotice() {
        XCTAssertNil(AttachmentSizeGuard.notice(files: [(25_000_000, "a.bin")], estimatedBytes: 34_300_000))
        XCTAssertEqual(AttachmentSizeGuard.notice(files: [(19_000_000, "a.mov"), (7_000_000, "b.zip")], estimatedBytes: 35_600_000),
                       "The attachments come to 26 MB, too large to send. Gmail's limit is 25 MB. Remove some to send.")
        XCTAssertEqual(AttachmentSizeGuard.notice(files: [(25_000_000, "a.bin")], estimatedBytes: 35_100_000),
                       "With the text, this message is too large to send. Gmail's limit is 25 MB. Shorten the text or remove an attachment.")
    }

    // MARK: - The compose model

    private func model(_ intent: ComposeModel.Intent = .new(to: ""), store: MailStore? = nil,
                       composing: ComposeModelTests.FakeComposing = .init(),
                       outbox: ComposeModelTests.FakeOutboxing = .init(),
                       fetch: ComposeModelTests.FakeAttachmentFetch? = nil) async throws -> ComposeModel {
        let s = try store ?? MailStore()
        let m: ComposeModel
        if let fetch {
            m = await ComposeModel(intent: intent, store: s, composing: composing, outbox: outbox, attachmentFetch: fetch)
        } else {
            m = await ComposeModel(intent: intent, store: s, composing: composing, outbox: outbox)
        }
        m.to = "a@b.com"
        return m
    }

    private func replaceFiles(_ m: ComposeModel, _ files: [ComposeAttachment]) {
        for a in m.attachments { m.removeAttachment(id: a.id) }
        m.addAttachments(files)
    }

    private func file(_ name: String, _ bytes: Int) -> ComposeAttachment {
        ComposeAttachment(filename: name, mimeType: "application/octet-stream", data: Data(count: bytes))
    }

    /// Two files each fine alone go over together; removing either brings Send back.
    func testTwoFilesCrossTheLimitAndRemovingOneClearsIt() async throws {
        let m = try await model()
        m.addAttachments([file("a.bin", 13_000_000)])
        XCTAssertNil(m.attachmentSizeNotice)
        XCTAssertTrue(m.canSend)
        m.addAttachments([file("b.bin", 12_600_000)])
        XCTAssertNotNil(m.attachmentSizeNotice)
        XCTAssertFalse(m.canSend)
        m.removeAttachment(id: m.attachments[0].id)
        XCTAssertNil(m.attachmentSizeNotice)
        XCTAssertTrue(m.canSend)
        m.autosaveTask?.cancel()
    }

    /// Send (and Send & Archive) through `requestSend` does nothing while over: nothing queued, and no
    /// failure banner on top of the notice already showing.
    func testRequestSendDoesNothingWhileOver() async throws {
        let ob = ComposeModelTests.FakeOutboxing()
        let m = try await model(outbox: ob)
        m.addAttachments([file("a.bin", 13_000_000), file("b.bin", 12_600_000)])
        await m.requestSend(archiving: false)
        await m.requestSend(archiving: true)
        XCTAssertNil(ob.enqueued)
        XCTAssertEqual(m.sendState, .editing)
        m.autosaveTask?.cancel()
    }

    /// A photo inside the text counts: a file just under alone is over with the photo beside it.
    func testAPhotoInTheTextCounts() async throws {
        let m = try await model()
        let photo = try XCTUnwrap(InlinePhoto(data: TestImages.data(600, 600), filename: "a.png", size: .actual))
        let photoBytes = photo.asAttachment.data.count
        // The largest file that fits with this body and these headers, found against the guard itself.
        var lo = 0, hi = 40_000_000
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            replaceFiles(m, [file("a.bin", mid)])
            if m.attachmentSizeNotice == nil { lo = mid } else { hi = mid - 1 }
        }
        replaceFiles(m, [file("a.bin", lo - photoBytes / 4)])
        XCTAssertTrue(m.canSend, "just under without the photo")
        m.body = NSAttributedString(attachment: InlinePhotoAttachment(photo))
        XCTAssertFalse(m.canSend, "the photo (\(photoBytes) bytes) takes it over")
        m.autosaveTask?.cancel()
    }

    /// The typed text counts too, through the same estimate.
    func testTypedTextCounts() async throws {
        let m = try await model()
        replaceFiles(m, [file("a.bin", 25_000_000)])
        XCTAssertTrue(m.canSend)
        m.body = NSAttributedString(string: String(repeating: "x", count: 400_000))
        XCTAssertFalse(m.canSend, "400,000 characters (sent twice, as text and HTML) take 25 MB over")
        XCTAssertTrue(m.attachmentSizeNotice?.hasPrefix("With the text") == true, m.attachmentSizeNotice ?? "nil")
        m.autosaveTask?.cancel()
    }

    /// A forward's re-attached files count like any other.
    func testAForwardsFilesCount() async throws {
        let s = try MailStore()
        try await s.upsertThreads([Thread(id: "T")])
        try await s.upsertMessages([Message(id: "m1", threadId: "T", sender: "Jane <jane@x.com>", subject: "Hi",
                                            internalDate: Date(timeIntervalSince1970: 1))])
        try await s.upsertAttachment(Attachment(id: "att-1", messageId: "m1", filename: "video.mov",
                                                mimeType: "video/quicktime", size: 26_000_000))
        let fetch = ComposeModelTests.FakeAttachmentFetch()
        fetch.bytesByID = ["att-1": Data(count: 26_000_000)]
        let m = try await model(.forward(parentID: "m1"), store: s, fetch: fetch)
        XCTAssertEqual(m.attachments.count, 1)
        XCTAssertFalse(m.canSend)
        XCTAssertNotNil(m.attachmentSizeNotice)
    }

    /// Over the limit, the draft still saves (with its files): the guard is about Send only.
    func testTheDraftStillSavesWhileOver() async throws {
        let c = ComposeModelTests.FakeComposing()
        let m = try await model(composing: c)
        m.subject = "Big"
        m.addAttachments([file("a.bin", 26_000_000)])
        m.autosaveTask?.cancel()
        await m.saveDraftNow()
        XCTAssertEqual(c.saveDraftCallCount, 1)
        XCTAssertEqual(c.lastSavedAttachments?.map(\.filename), ["a.bin"])
    }

    /// The menu bar's Send (⌘Return) reads a COPY of the front window's `canSend`, set by that window
    /// (fix round 1, item 2), so the menu observes one Bool rather than every keystroke. Only the window
    /// in front may set it, and it goes with the window.
    func testTheMenusSendMirrorsTheFrontWindow() async throws {
        let m = try await model()
        let front = FrontCompose()
        let window = NSWindow(), other = NSWindow()
        m.addAttachments([file("a.bin", 26_000_000)])
        front.became(window, canSend: m.canSend, send: {})
        XCTAssertFalse(front.canSend)
        front.update(other, canSend: true)
        XCTAssertFalse(front.canSend, "a window not in front set the menu")
        replaceFiles(m, [])
        front.update(window, canSend: m.canSend)
        XCTAssertTrue(front.canSend)
        front.left(window)
        XCTAssertFalse(front.canSend, "no compose window in front")
        m.autosaveTask?.cancel()
    }

    /// Plain typing with nothing attached never reaches the estimate (fix round 1, item 2).
    func testNoFilesNoNotice() async throws {
        let m = try await model()
        m.body = NSAttributedString(string: String(repeating: "x", count: 30_000_000))
        XCTAssertNil(m.attachmentSizeNotice)
        XCTAssertTrue(m.canSend)
        m.autosaveTask?.cancel()
    }

    // MARK: - Reading a file (the memory half)

    private func physFootprint() -> Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return kr == KERN_SUCCESS ? Int(info.phys_footprint) : 0
    }

    private func tempFile(_ bytes: Int) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("gre293-\(UUID().uuidString).bin")
        XCTAssertTrue(FileManager.default.createFile(atPath: url.path, contents: nil))
        let h = try FileHandle(forWritingTo: url)
        try h.truncate(atOffset: UInt64(bytes))   // sparse: no memory of ours is spent making it
        try h.close()
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func patterned(_ bytes: Int, _ value: UInt8) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("gre293-\(UUID().uuidString).bin")
        try Data(repeating: value, count: bytes).write(to: url)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    /// A large file is MAPPED, not read into memory: attaching 64 MiB costs the app (almost) nothing
    /// until the bytes are encoded at send or save. The mapping is of the app's own copy.
    func testALargeFileIsMappedRatherThanReadIntoMemory() async throws {
        let m = try await model()
        let url = try tempFile(64 * 1024 * 1024)
        let before = physFootprint()
        m.attachFiles([url])
        let grew = physFootprint() - before
        let a = try XCTUnwrap(m.attachments.first)
        XCTAssertEqual(a.data.count, 64 * 1024 * 1024)
        XCTAssertEqual(a.filename, url.lastPathComponent)
        XCTAssertLessThan(grew, 16 * 1024 * 1024, "attaching 64 MiB grew the footprint by \(grew) bytes")
        m.releaseStagedFiles()
        m.autosaveTask?.cancel()
    }

    /// Fix round 1, item 1: what is mapped is a PRIVATE copy in the app's own folder, never the user's
    /// file, so changing, shortening or deleting the original (or ejecting its disk) cannot reach the
    /// attached bytes, and cannot crash the app when they are read at a save or a send.
    func testALargeFileIsAPrivateCopyNotTheUsersFile() async throws {
        let m = try await model()
        let size = 2 * 1024 * 1024
        let url = try patterned(size, 0xAB)
        m.attachFiles([url])
        let a = try XCTUnwrap(m.attachments.first)
        // Rewritten in place, as a program saving without replacing the file would.
        let h = try FileHandle(forWritingTo: url)
        try h.write(contentsOf: Data(repeating: 0xCD, count: size))
        try h.close()
        XCTAssertEqual(a.data.first, 0xAB, "the attached bytes followed the user's file")
        XCTAssertEqual(a.data.last, 0xAB)
        try FileManager.default.removeItem(at: url)
        XCTAssertEqual(a.data[size / 2], 0xAB)
        let copy = try XCTUnwrap(a.stagedCopy, "a large file is staged")
        XCTAssertTrue(copy.path.hasPrefix(m.stagingDirectory.path), copy.path)
        XCTAssertTrue(FileManager.default.fileExists(atPath: copy.path))
        m.releaseStagedFiles()
        m.autosaveTask?.cancel()
    }

    /// The copies go when they are no longer wanted: the file's own when it is removed, and all of them
    /// when the window closes (`releaseStagedFiles`) or the send is committed to the outbox.
    func testStagedCopiesAreDeletedOnRemoveCloseAndSend() async throws {
        let m = try await model()
        m.attachFiles([try patterned(1 << 20, 1), try patterned(1 << 20, 2), try patterned(1 << 20, 3)])
        let copies = m.attachments.compactMap(\.stagedCopy)
        guard copies.count == 3 else { return XCTFail("expected 3 staged copies, got \(copies.count)") }
        m.removeAttachment(id: m.attachments[0].id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: copies[0].path), "removed file's copy kept")
        XCTAssertTrue(FileManager.default.fileExists(atPath: copies[1].path))
        m.releaseStagedFiles()
        XCTAssertFalse(FileManager.default.fileExists(atPath: m.stagingDirectory.path), "copies kept after close")
        XCTAssertEqual(m.attachments.count, 2, "closing does not touch what is attached")
        XCTAssertEqual(m.attachments[0].data.first, 2, "the mapped bytes outlive the copy's name")

        let ob = ComposeModelTests.FakeOutboxing()
        let sender = try await model(outbox: ob)
        sender.attachFiles([try patterned(1 << 20, 4)])
        let staged = try XCTUnwrap(sender.attachments.first?.stagedCopy)
        await sender.requestSend(archiving: false)
        XCTAssertEqual(sender.sendState, .queued)
        XCTAssertEqual(ob.enqueued?.attachments.first?.data.first, 4)
        XCTAssertFalse(FileManager.default.fileExists(atPath: staged.path), "copy kept after the send committed")
        m.autosaveTask?.cancel()
    }

    /// Small files are read whole, as before, with their type from the extension and no copy; a
    /// directory and a web URL attach nothing (a web URL would be a blocking download on the main
    /// actor, review I4).
    func testReadingSmallFilesDirectoriesAndWebURLs() async throws {
        let m = try await model()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("gre293-\(UUID().uuidString).pdf")
        try Data("%PDF-1.5 hello".utf8).write(to: url)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        m.attachFiles([url, FileManager.default.temporaryDirectory, URL(string: "https://example.com/a.pdf")!])
        XCTAssertEqual(m.attachments.count, 1)
        let a = try XCTUnwrap(m.attachments.first)
        XCTAssertEqual(a.data, Data("%PDF-1.5 hello".utf8))
        XCTAssertEqual(a.mimeType, "application/pdf")
        XCTAssertNil(a.stagedCopy)
        m.autosaveTask?.cancel()
    }
}
