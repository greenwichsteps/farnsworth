import XCTest
import AppKit
@testable import FarnsworthUI
import MailStore

@MainActor
final class AttachmentWarningModelTests: XCTestCase {
    private typealias FakeComposing = ComposeModelTests.FakeComposing
    private typealias FakeOutboxing = ComposeModelTests.FakeOutboxing

    private func model(_ ob: FakeOutboxing, intent: ComposeModel.Intent = .new(to: "")) async throws -> ComposeModel {
        let s = try MailStore()
        try await s.upsertThreads([Thread(id: "T")])
        try await s.upsertMessages([Message(id: "m1", threadId: "T", sender: "Jane <jane@x.com>",
            toRecipients: "me@self.com", subject: "Hi", internalDate: Date(timeIntervalSince1970: 1))])
        try await s.setBody(MessageBody(messageId: "m1", html: nil, plain: "see the attached from Jane"), messageID: "m1")
        let m = await ComposeModel(intent: intent, store: s, composing: FakeComposing(), outbox: ob)
        m.to = "a@b.com"; m.subject = "S"
        return m
    }

    func testMentionWithNothingAttachedAsksAndDoesNotSend() async throws {
        let ob = FakeOutboxing()
        let m = try await model(ob)
        m.body = NSAttributedString(string: "Please see the attached.")
        await m.requestSend(archiving: false)
        XCTAssertEqual(m.attachmentPrompt, .send)
        XCTAssertNil(ob.enqueued)
        XCTAssertNotEqual(m.sendState, .queued)
    }

    func testSendAnywayQueuesAndIsNotAskedAgain() async throws {
        let ob = FakeOutboxing()
        let m = try await model(ob)
        m.body = NSAttributedString(string: "Please see the attached.")
        await m.requestSend(archiving: false)
        await m.confirmAttachmentPrompt()
        XCTAssertEqual(m.sendState, .queued)
        XCTAssertNil(m.attachmentPrompt)
        XCTAssertEqual(ob.enqueued?.to, "a@b.com")
        XCTAssertFalse(m.shouldWarnAboutAttachment, "answered once for this window")
    }

    func testCancelClearsAndSendsNothing() async throws {
        let ob = FakeOutboxing()
        let m = try await model(ob)
        m.body = NSAttributedString(string: "attached")
        await m.requestSend(archiving: false)
        m.cancelAttachmentPrompt()
        XCTAssertNil(m.attachmentPrompt)
        XCTAssertNil(ob.enqueued)
        await m.requestSend(archiving: false)
        XCTAssertEqual(m.attachmentPrompt, .send, "Cancel does not count as an answer")
    }

    func testAFileSilencesIt() async throws {
        let ob = FakeOutboxing()
        let m = try await model(ob)
        m.body = NSAttributedString(string: "see attached")
        m.addAttachments([ComposeAttachment(filename: "r.pdf", mimeType: "application/pdf", data: Data([1]))])
        await m.requestSend(archiving: false)
        XCTAssertNil(m.attachmentPrompt)
        XCTAssertEqual(m.sendState, .queued)
    }

    func testNoMentionSendsStraightAway() async throws {
        let ob = FakeOutboxing()
        let m = try await model(ob)
        m.body = NSAttributedString(string: "hello")
        await m.requestSend(archiving: false)
        XCTAssertEqual(m.sendState, .queued)
    }

    func testTheQuotedOriginalNeverCounts() async throws {
        let ob = FakeOutboxing()
        let m = try await model(ob, intent: .reply(parentID: "m1"))
        XCTAssertTrue(m.body.string.contains("attached"), "fixture: the quote says attached")
        await m.requestSend(archiving: false)
        XCTAssertNil(m.attachmentPrompt)
        XCTAssertEqual(m.sendState, .queued)
    }

    func testSendAndArchiveAsksThenArchivesOnConfirm() async throws {
        let ob = FakeOutboxing()
        let m = try await model(ob, intent: .reply(parentID: "m1"))
        let typed = NSMutableAttributedString(string: "I attached it.\n")
        typed.append(m.body)
        m.body = typed
        await m.requestSend(archiving: true)
        XCTAssertEqual(m.attachmentPrompt, .sendAndArchive)
        XCTAssertNil(m.archiveOnSendThreadID)
        await m.confirmAttachmentPrompt()
        XCTAssertEqual(m.sendState, .queued)
        XCTAssertEqual(m.archiveOnSendThreadID, "T")
    }

    // MARK: review fixes

    func testAnInlinePhotoSilencesIt() async throws {
        let ob = FakeOutboxing()
        let m = try await model(ob)
        let photo = try XCTUnwrap(InlinePhoto(data: TestImages.data(40, 40), filename: "a.png", size: .actual))
        let text = NSMutableAttributedString(string: "see attached ")
        text.append(InlinePhotoAttachment.string(for: photo))
        m.body = text
        XCTAssertFalse(m.shouldWarnAboutAttachment)
        await m.requestSend(archiving: false)
        XCTAssertNil(m.attachmentPrompt)
        XCTAssertEqual(m.sendState, .queued)
    }

    /// Live on the Mac mini (2026-11-09): a reply to an email with a picture in it never warned, because
    /// the quote carries that picture along (GRE-550) and every picture in the body counted as an
    /// attachment. Only what the user added counts: files, and pictures in their own text.
    func testAPictureInsideTheQuoteDoesNotSilenceIt() async throws {
        let m = try await model(FakeOutboxing())
        let photo = try XCTUnwrap(InlinePhoto(data: TestImages.data(40, 40), filename: "image.jpeg", size: .actual))
        let body = NSMutableAttributedString(string: "I have attached it here.\n\n")
        body.append(NSAttributedString(string: "On x, Jane wrote:\n> Forms below.\n> ", attributes: [.fwQuote: true]))
        let quoted = NSMutableAttributedString(attributedString: InlinePhotoAttachment.string(for: photo))
        quoted.addAttribute(.fwQuote, value: true, range: NSRange(location: 0, length: quoted.length))
        body.append(quoted)
        m.body = body
        XCTAssertTrue(m.shouldWarnAboutAttachment, "the quote's picture is not something the user attached")
        let typed = NSMutableAttributedString(string: "I have attached it here. ")
        typed.append(InlinePhotoAttachment.string(for: photo))
        typed.append(body)
        m.body = typed
        XCTAssertFalse(m.shouldWarnAboutAttachment, "a picture in the user's own text still silences it")
    }

    /// Ruling M2: an answer typed between quoted lines sits after the first quote mark and is not read.
    func testAnswerTypedInsideTheQuoteIsNotScanned() async throws {
        let m = try await model(FakeOutboxing())
        let body = NSMutableAttributedString(string: "Thanks.\n")
        body.append(NSAttributedString(string: "> quoted line\n", attributes: [.fwQuote: true]))
        body.append(NSAttributedString(string: "I attached it here\n", attributes: [.fwQuote: true]))
        m.body = body
        XCTAssertFalse(m.shouldWarnAboutAttachment)
    }

    private struct SigListing: SendAsListing {
        let html: String
        func addresses(accountId: String) async throws -> [SendAsIdentity] {
            [SendAsIdentity(email: "me@self.com", signatureHTML: html, isPrimary: true)]
        }
    }

    private func signed(_ html: String) async throws -> ComposeModel {
        let m = await ComposeModel(intent: .new(to: ""), store: try MailStore(), composing: FakeComposing(),
                                   outbox: FakeOutboxing(), sendAs: SigListing(html: html))
        XCTAssertNotNil(m.signatureHTML, "fixture: the signature loaded")
        return m
    }

    /// A reopened draft keeps its signature in the editor when text follows it (`.inside`); the
    /// signature's own "attached" wording is not the user's.
    func testASignatureHeldInTheEditorIsNotScanned() async throws {
        let m = try await signed("<div>Lee Wang<br>See the attached card</div>")
        m.body = NSAttributedString(string: "Hello\n\nLee Wang\nSee the attached card\n\nP.S. bye")
        XCTAssertFalse(m.shouldWarnAboutAttachment)
        m.body = NSAttributedString(string: "Hello\n\nLee Wang\nSee the attached card")
        XCTAssertFalse(m.shouldWarnAboutAttachment)
        m.body = NSAttributedString(string: "I attached it.\n\nLee Wang\nSee the attached card\n\nP.S. bye")
        XCTAssertTrue(m.shouldWarnAboutAttachment, "the user's own words still count")
    }

    func testTheAlertDefaultsToCancel() {
        let alert = AttachmentAlert.make()
        XCTAssertEqual(alert.buttons.map(\.title), ["Cancel", "Send Anyway"])
        // AppKit gives a button titled Cancel the Escape key and then gives NO button Return, so neither
        // was the blue default and Return did nothing (founder, live, 2026-11-10). Cancel takes Return.
        XCTAssertEqual(alert.buttons.first?.keyEquivalent, "\r", "Cancel is the default: blue, and Return cancels")
        XCTAssertEqual(alert.buttons.last?.keyEquivalent, "", "Send Anyway takes a click")
        XCTAssertTrue(AttachmentAlert.isSend(.alertSecondButtonReturn))
        XCTAssertFalse(AttachmentAlert.isSend(.alertFirstButtonReturn))
        XCTAssertFalse(alert.messageText.contains("\u{2014}") || alert.informativeText.contains("\u{2014}"))
    }
}
