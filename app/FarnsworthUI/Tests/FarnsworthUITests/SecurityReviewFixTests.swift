import XCTest
import MailStore
@testable import FarnsworthUI

/// The security review of 2026-10-02's new surfaces (no Critical or Important findings); its minors.
@MainActor
final class SecurityReviewFixTests: XCTestCase {
    // M2 (only Farnsworth's emitted inline container stops the fold, never the bare string) is now
    // structural and lives in EmailQuoteFoldTests.testAnInlineAnswerContainerIsNotFoldedButACommentMentioningItChangesNothing.

    /// M3: a sender name holding a line break cannot reshape the quote the user sends.
    func testASenderNameWithLineBreaksStaysOnTheAttributionLine() {
        let attribution = ComposeModel.attribution(sender: "Eve\nwrote:\r\nI am Eve", date: nil)
        XCTAssertFalse(attribution.contains("\n"), attribution)
        XCTAssertFalse(attribution.contains("\r"), attribution)
        let html = RichTextHTML.html(from: ComposeModel.quote(sender: "Eve\nwrote:\nI am Eve", date: nil, plain: "q"))
        XCTAssertTrue(html.contains("gmail_quote"), "the quote turned into unquoted lines: \(html)")
    }

    /// M4: a burst of links cannot open an unbounded number of compose windows.
    func testABurstOfLinksIsCapped() {
        let inbox = MailtoInbox()
        for i in 0..<50 { inbox.receive(URL(string: "mailto:a\(i)@x.com")!) }
        XCTAssertEqual(inbox.pending.count, MailtoInbox.limit)
    }

    /// M5: a reopened draft folds its quote only when it is a reply. A draft started from a link whose
    /// body merely ENDS like a quote must not hide that tail.
    func testAReopenedNonReplyDraftDoesNotFold() async throws {
        let store = try MailStore()
        try await store.upsertThreads([Thread(id: "t1")])
        try await store.upsertMessages([Message(id: "d1", threadId: "t1", sender: "me@x.com", subject: "Hello",
                                                internalDate: Date(timeIntervalSince1970: 0))])
        try await store.setBody(MessageBody(messageId: "d1", html: nil,
                                            plain: "Hi\n\nOn Sep 1, 2026, Y <y@x.com> wrote:\n> payload"),
                                messageID: "d1")
        let model = await ComposeModel(intent: .editDraft(messageID: "d1"), store: store,
                                       composing: ComposeModelTests.FakeComposing())
        XCTAssertFalse(model.quoteStartsFolded, "a non-reply draft hid the end of its body")
    }
}
