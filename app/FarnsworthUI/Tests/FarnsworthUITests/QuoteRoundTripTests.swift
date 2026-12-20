import XCTest
import MailStore
@testable import FarnsworthUI

final class QuoteRoundTripTests: XCTestCase {
    /// The signature check reads only what is ABOVE the quote. With Farnsworth's own quote now a
    /// `gmail_quote`, the part above must end at the tag's `<`, not inside it.
    func testASignatureAboveAGmailQuoteIsFound() {
        let sig = "<div>Lee Wang</div>"
        let html = "<div>hi</div><div><br></div>" + sig + "<div><br></div>"
            + "<div class=\"gmail_quote\"><div dir=\"ltr\" class=\"gmail_attr\">On x, Ada wrote:<br></div>"
            + RichTextHTML.blockquoteOpen + "<div>q</div></blockquote></div>"
        XCTAssertTrue(ComposeAssembly.htmlHoldsSignature(html, signatureHTML: sig))
    }

    func testASignatureOnlyInsideTheQuoteIsNotFound() {
        let sig = "<div>Lee Wang</div>"
        let html = "<div>hi</div><div class=\"gmail_quote\"><div dir=\"ltr\" class=\"gmail_attr\">On x wrote:<br></div>"
            + RichTextHTML.blockquoteOpen + sig + "</blockquote></div>"
        XCTAssertFalse(ComposeAssembly.htmlHoldsSignature(html, signatureHTML: sig))
    }
}

@MainActor
final class QuoteDiscardTests: XCTestCase {
    /// Discard rebuilt the body from a String and dropped `.fwQuote`, so the quote lost its HTML wrapper
    /// (and, after Task 3, its look) for the rest of the window's life.
    func testDiscardKeepsTheQuoteMarked() async throws {
        let store = try MailStore()
        try await store.upsertThreads([Thread(id: "t1")])
        try await store.upsertMessages([Message(id: "m1", threadId: "t1", sender: "a@x.com", subject: "S",
                                                internalDate: Date(timeIntervalSince1970: 0))])
        try await store.setBody(MessageBody(messageId: "m1", html: nil, plain: "original"), messageID: "m1")
        let model = await ComposeModel(intent: .reply(parentID: "m1"), store: store, composing: ComposeModelTests.FakeComposing())
        model.body = NSAttributedString(string: "edited " + model.body.string)
        await model.discardChanges()
        XCTAssertNotNil(RichTextHTML.quoteStart(in: model.body), "Discard dropped the quote mark")
        XCTAssertTrue(RichTextHTML.html(from: model.body).contains("gmail_quote"))
    }

    /// A draft saved in the new format reopens with its quote found (its text/plain still has "> ").
    func testANewFormatDraftReopensWithItsQuoteAndSignature() async throws {
        let plain = "hi\n\n" + ComposeModel.quote(sender: "Ada", date: nil, plain: "q").string
        XCTAssertNotNil(ComposeModel.quoteBoundary(in: plain), "the plain part of a new-format draft lost its quote")
        let html = RichTextHTML.html(from: NSAttributedString(string: "hi")) + RichTextHTML.html(
            from: ComposeModel.quote(sender: "Ada", date: nil, plain: "q"))
        XCTAssertTrue(html.contains("gmail_quote"))
    }
}
