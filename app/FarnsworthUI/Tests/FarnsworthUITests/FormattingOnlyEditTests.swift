import XCTest
import AppKit
import MailStore
@testable import FarnsworthUI

/// A change of formatting alone (bold, a colour, a Quote) changes no character. It was not dirty, so it
/// was not autosaved and not saved on close, and it was lost (chain review, 2026-11-03).
@MainActor
final class FormattingOnlyEditTests: XCTestCase {
    private func store() async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertThreads([Thread(id: "T")])
        try await s.upsertMessages([Message(id: "m1", threadId: "T", sender: "Jane <jane@x.com>",
            toRecipients: "bob@y.com", subject: "Hi", internalDate: Date(timeIntervalSince1970: 1))])
        try await s.setBody(MessageBody(messageId: "m1", html: nil, plain: "original body"), messageID: "m1")
        return s
    }

    private func restyled(_ body: NSAttributedString, _ key: NSAttributedString.Key, _ value: Any) -> NSAttributedString {
        let m = NSMutableAttributedString(attributedString: body)
        m.addAttribute(key, value: value, range: NSRange(location: 0, length: min(8, m.length)))
        return m
    }

    func testBoldAloneIsAnEditAndIsSavedOnClose() async throws {
        let c = ComposeModelTests.FakeComposing()
        c.gmailMessageIDs["draft-1"] = "m1"
        let m = await ComposeModel(intent: .editDraft(messageID: "m1"), store: try await store(), composing: c)
        XCTAssertFalse(m.isDirty)
        m.body = restyled(m.body, .font, NSFont.boldSystemFont(ofSize: 13))
        XCTAssertTrue(m.isDirty)
        await m.finalizeOnClose()
        XCTAssertEqual(c.updateDraftCallCount, 1)
        XCTAssertTrue(c.lastUpdatedHTML?.contains("<b>") == true, c.lastUpdatedHTML ?? "nil")
    }

    func testAQuoteOrAColourAloneIsAnEdit() async throws {
        let m = await ComposeModel(intent: .editDraft(messageID: "m1"), store: try await store(),
                                   composing: ComposeModelTests.FakeComposing())
        let start = m.body
        m.body = restyled(start, .fwBlockQuote, true)
        XCTAssertTrue(m.isDirty, "a Quote")
        m.body = restyled(start, .fwTextColor, TextColor.allCases.last!.rawValue)
        XCTAssertTrue(m.isDirty, "a colour")
        m.body = start
        XCTAssertFalse(m.isDirty, "and back again is not")
    }

    /// Display state the editor paints is not an edit: the fold's muted colour, the editor's own text
    /// colour.
    func testDisplayColourIsNotAnEdit() async throws {
        let m = await ComposeModel(intent: .editDraft(messageID: "m1"), store: try await store(),
                                   composing: ComposeModelTests.FakeComposing())
        m.body = restyled(m.body, .foregroundColor, NSColor.secondaryLabelColor)
        XCTAssertFalse(m.isDirty)
    }
}
