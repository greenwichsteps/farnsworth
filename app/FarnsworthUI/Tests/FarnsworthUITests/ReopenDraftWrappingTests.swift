import XCTest
import MailStore
@testable import FarnsworthUI

/// A draft Gmail web saved reopens as its paragraphs, not as Gmail's plain part, which Gmail wraps at
/// about 76 characters (live check, 2026-11-04: the wraps became real line breaks in the editor, and
/// the next save wrote them into the HTML, so Gmail web showed them too).
@MainActor
final class ReopenDraftWrappingTests: XCTestCase {
    typealias FakeComposing = ComposeModelTests.FakeComposing

    private static let sentence = "Okay there are different ideas of what the thing says and what the idea says what are we "
        + "actually trying to accomplish with this test."

    private func store(html: String?, plain: String) async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertLabels([Label(id: "DRAFT", name: "Drafts", type: "system")])
        try await s.upsertThreads([Thread(id: "D")])
        try await s.upsertMessages([Message(id: "d1", threadId: "D", toRecipients: "bob@y.com", subject: "Plans")])
        try await s.upsertMessageLabels([MessageLabel(messageId: "d1", labelId: "DRAFT")])
        try await s.setBody(MessageBody(messageId: "d1", html: html, plain: plain), messageID: "d1")
        return s
    }

    private func open(_ s: MailStore) async -> ComposeModel {
        await ComposeModel(intent: .editDraft(messageID: "d1"), store: s, composing: FakeComposing(),
                           bodyFetch: NoBodyFetch())
    }

    /// Gmail web's own shape: one `div` per paragraph, and the plain part hard-wrapped.
    func testAGmailWebDraftOpensUnwrapped() async throws {
        let html = #"<div dir="ltr">\#(Self.sentence)<div>now these are changes</div></div>"#
        let plain = "Okay there are different ideas of what the thing says and what the idea \r\n"
            + "says what are we actually trying to accomplish with this test.\r\nnow these are changes\r\n"
        let m = await open(try await store(html: html, plain: plain))
        XCTAssertEqual(m.body.string, Self.sentence + "\nnow these are changes")
        XCTAssertFalse(m.isDirty)
    }

    /// This app's own draft reads back exactly as it was written.
    func testOurOwnDraftOpensAsItWasWritten() async throws {
        let typed = NSAttributedString(string: "Hello Bob,\n\n" + Self.sentence + "\nThanks")
        let m = await open(try await store(html: RichTextHTML.html(from: typed), plain: RichTextHTML.plainText(from: typed)))
        XCTAssertEqual(m.body.string, typed.string)
    }

    /// Two blank lines stay two, and a reply's quote, blank quoted line included, reads back as written.
    func testOurOwnReplyDraftOpensAsItWasWritten() async throws {
        let mine = "Thanks!\n\n\nSee you then.\n\n"
        let quote = "On Mon, A <a@x.com> wrote:\n> line one\n>\n> line two"
        let typed = NSMutableAttributedString(string: mine + quote)
        typed.addAttribute(.fwQuote, value: true, range: NSRange(location: (mine as NSString).length, length: (quote as NSString).length))
        let m = await open(try await store(html: RichTextHTML.html(from: typed), plain: RichTextHTML.plainText(from: typed)))
        XCTAssertEqual(m.body.string, typed.string)
    }

    /// With no HTML part there is nothing better than the plain one.
    func testAPlainOnlyDraftOpensFromItsPlainPart() async throws {
        let m = await open(try await store(html: nil, plain: "Just text\nhere"))
        XCTAssertEqual(m.body.string, "Just text\nhere")
    }
}
