import XCTest
import WebKit
@testable import FarnsworthUI
import MailStore

/// Reply quotes the selected text (founder, 2026-09-29, parity with other Mac mail apps).
@MainActor
final class QuoteSelectionTests: XCTestCase {
    private typealias F = MultiAccountComposeTests

    func testASelectionIsTrimmedAndNothingIsNotAQuote() {
        XCTAssertEqual(EmailSelection.quotable("  the part I mean \n"), "the part I mean")
        XCTAssertNil(EmailSelection.quotable("   \n "))
        XCTAssertNil(EmailSelection.quotable(nil))
    }

    private func store() async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertAccount(Account(id: F.a, email: F.aEmail, sortIndex: 0))
        try await s.upsertLabels([Label(id: "INBOX", name: "INBOX", type: "system")])
        try await s.upsertThreads([Thread(id: "T")])
        try await s.upsertMessages([Message(id: "M", threadId: "T", sender: "Jane <jane@x.com>",
                                            toRecipients: F.aEmail, subject: "Plans",
                                            internalDate: Date(timeIntervalSince1970: 1))])
        try await s.upsertMessageLabels([MessageLabel(messageId: "M", labelId: "INBOX")])
        try await s.setBody(MessageBody(messageId: "M", html: nil,
                                        plain: "First paragraph about lunch.\n\nSecond paragraph about the budget."),
                            messageID: "M")
        return s
    }

    private func compose(_ intent: ComposeModel.Intent, quoting selection: String?) async throws -> ComposeModel {
        await ComposeModel(intent: intent, store: try await store(), composing: F.RecordingComposing(),
                           outbox: F.RecordingOutbox(), sendAs: F.RecordingSendAs(), quotedSelection: selection)
    }

    func testAReplyQuotesOnlyTheSelection() async throws {
        let m = try await compose(.reply(parentID: "M", accountId: F.a), quoting: "the budget")
        XCTAssertTrue(m.body.string.contains("> the budget"), m.body.string)
        XCTAssertFalse(m.body.string.contains("lunch"), "the whole message was quoted anyway")
    }

    func testReplyAllQuotesTheSelectionToo() async throws {
        let m = try await compose(.replyAll(parentID: "M", accountId: F.a), quoting: "the budget")
        XCTAssertFalse(m.body.string.contains("lunch"))
    }

    func testWithNothingSelectedTheWholeMessageIsQuoted() async throws {
        let m = try await compose(.reply(parentID: "M", accountId: F.a), quoting: nil)
        XCTAssertTrue(m.body.string.contains("lunch") && m.body.string.contains("budget"))
    }

    /// A forward passes the message on, so it always carries all of it.
    func testAForwardIgnoresTheSelection() async throws {
        let m = try await compose(.forward(parentID: "M", accountId: F.a), quoting: "the budget")
        XCTAssertTrue(m.body.string.contains("lunch"))
    }

    func testAQuotedSelectionIsNotAnEdit() async throws {
        let m = try await compose(.reply(parentID: "M", accountId: F.a), quoting: "the budget")
        XCTAssertFalse(m.isDirty, "closing an untouched reply would prompt and autosave (GRE-469)")
    }

    /// A REAL web view configured as `EmailWebView` configures one (content JavaScript off), with a
    /// selection made from the isolated world: `EmailSelection` must read it there, and only for the
    /// message it is registered under.
    func testTheSelectionIsReadFromTheMessagesOwnWebView() async throws {
        let config = WKWebViewConfiguration()
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        let web = WKWebView(frame: NSRect(x: 0, y: 0, width: 400, height: 300), configuration: config)
        let loaded = expectation(description: "loaded")
        final class Nav: NSObject, WKNavigationDelegate {
            let done: () -> Void
            init(_ done: @escaping () -> Void) { self.done = done }
            func webView(_ w: WKWebView, didFinish n: WKNavigation!) { done() }
        }
        let nav = Nav { loaded.fulfill() }
        web.navigationDelegate = nav
        web.loadHTMLString("<p>First about lunch.</p><p id=b>Second about the budget.</p>", baseURL: nil)
        await fulfillment(of: [loaded], timeout: 15)

        let world = WKContentWorld.world(name: "farnsworth-measure")
        _ = try? await web.evaluateJavaScript(
            "window.getSelection().selectAllChildren(document.getElementById('b')); true", in: nil, contentWorld: world)
        let mine = MessageRef(accountId: F.a, id: "M")
        EmailSelection.shared.register(web, for: mine)
        defer { EmailSelection.shared.unregister(web, for: mine) }

        let read = await EmailSelection.shared.selectedText(in: mine)
        let other = await EmailSelection.shared.selectedText(in: MessageRef(accountId: F.a, id: "other"))

        XCTAssertEqual(read, "Second about the budget.")
        XCTAssertNil(other, "another message's reply quoted this one's selection")
        withExtendedLifetime(nav) {}
    }
}
