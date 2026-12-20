import XCTest
import SwiftUI
import AppKit
@testable import FarnsworthUI
import MailStore

@MainActor
final class LoginCodeBarTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func message(body: RenderBody, age: TimeInterval = 60, labels: Set<String> = ["INBOX"],
                         sender: String = "no-reply@example.com") -> ReadingMessage {
        var m = ReadingMessage(id: "m1", accountId: Account.migratedID, sender: "Example",
                               senderAddress: sender, senderAddressDisplay: sender,
                               date: "", dateCompact: "", snippet: "", isUnread: true, isStarred: false,
                               isSent: false, isDraft: false, isInTrash: false, to: [], cc: [], bcc: [],
                               body: body, attachments: [], isInSpam: false, hasRemoteImages: false,
                               imagePolicy: .embeddedOnly)
        m.loginContext = LoginCode.Context(subject: "Sign in to Example", senderAddress: sender,
                                           receivedAt: now.addingTimeInterval(-age), labels: labels)
        m.loginWords = LoginCode.BodyWords(body)
        return m
    }

    func testTheOfferComesFromTheWholeBody() {
        let m = message(body: .html(#"<p>Hi.</p><p>Your sign-in code is <b>552019</b>.</p><a href="https://example.com/login">Sign in</a>"#))
        XCTAssertEqual(m.loginOffer(now: now)?.code, "552019")
        XCTAssertEqual(m.loginOffer(now: now)?.link?.host, "example.com")
        XCTAssertNil(m.loginOffer(now: now.addingTimeInterval(16 * 60)), "gone after 15 minutes")
    }

    func testNoContextNoOffer() {
        var m = message(body: .plain(visible: "Your code is 552019", quoted: nil))
        m.loginContext = nil
        XCTAssertNil(m.loginOffer(now: now))
    }

    func testNoWordsNoOffer() {
        var m = message(body: .plain(visible: "Your code is 552019", quoted: nil))
        XCTAssertNotNil(m.loginOffer(now: now))
        m.loginWords = nil
        XCTAssertNil(m.loginOffer(now: now))
    }

    /// The build path: a stored body is parsed where the message is built.
    func testABuiltMessageOffersItsCode() async throws {
        let s = try MailStore()
        try await s.upsertThreads([Thread(id: "T")])
        let received = Date().addingTimeInterval(-60)
        try await s.upsertMessages([Message(id: "m1", threadId: "T", sender: "Example <no-reply@example.com>",
                                            subject: "Hello", internalDate: received)])
        try await s.setBody(MessageBody(messageId: "m1", html: nil, plain: "Your sign-in code is 552019."), messageID: "m1")
        let model = ReadingPaneModel(store: s)
        await model.load(.thread("T"), accounts: [Account.migratedID])
        XCTAssertEqual(model.message("m1")?.loginOffer(now: Date())?.code, "552019")
    }

    /// The fill-in path: a body that arrives after the message was built (`.loading` first).
    func testABodyFilledInLaterOffersItsCode() async throws {
        let s = try MailStore()
        try await s.upsertThreads([Thread(id: "T")])
        try await s.upsertMessages([Message(id: "m1", threadId: "T", sender: "Example <no-reply@example.com>",
                                            subject: "Hello", internalDate: Date().addingTimeInterval(-60))])
        let model = ReadingPaneModel(store: s)
        await model.load(.thread("T"), accounts: [Account.migratedID], loadingBodies: ["m1"])
        XCTAssertEqual(model.message("m1")?.body, .loading)
        XCTAssertNil(model.message("m1")?.loginOffer(now: Date()), "nothing to read yet")

        try await s.setBody(MessageBody(messageId: "m1", html: nil, plain: "Your sign-in code is 552019."), messageID: "m1")
        await model.fillBodies(["m1"], for: .thread("T"))
        XCTAssertEqual(model.message("m1")?.loginOffer(now: Date())?.code, "552019")
    }

    /// The bar at the narrowest reading pane draws nothing outside it, light and dark.
    func testTheBarStaysInsideTheNarrowestPane() throws {
        let offer = LoginCode.Offer(code: "G-482913", link: URL(string: "https://accounts.averyveryverylongexampledomain.com/login"))
        for (name, palette) in [("light", Palette.light), ("dark", Palette.dark)] {
            let width = MailboxColumns.detailMin
            let view = HStack(spacing: 0) {
                LoginCodeBar(offer: offer, onCopy: { _ in }, onOpen: { _ in }).frame(width: width)
                Spacer(minLength: 0)
            }.frame(width: width + 200, alignment: .leading).environment(\.palette, palette)
            let host = NSHostingView(rootView: view)
            host.frame = NSRect(x: 0, y: 0, width: width + 200, height: max(host.fittingSize.height, 1))
            host.layoutSubtreeIfNeeded()
            let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            let from = Int((width + 2) * CGFloat(rep.pixelsWide) / host.bounds.width)
            var ink = 0
            for y in 0..<rep.pixelsHigh {
                for x in from..<rep.pixelsWide where (rep.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.02 { ink += 1 }
            }
            XCTAssertEqual(ink, 0, "the sign-in bar drew outside a \(width)pt pane")
            var inside = 0
            for y in 0..<rep.pixelsHigh {
                for x in 0..<min(from, rep.pixelsWide) where (rep.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.02 { inside += 1 }
            }
            XCTAssertGreaterThan(inside, 0, "the sign-in bar drew nothing at all (\(name)), so no ink outside proves nothing")
            if let out = ProcessInfo.processInfo.environment["FW_RENDER_DIR"] {
                try rep.representation(using: .png, properties: [:])!
                    .write(to: URL(fileURLWithPath: out + "/login-code-bar-\(name).png"))
            }
        }
    }

    // MARK: final fix wave

    /// One stored message, `age` seconds old, with an HTML body and a snippet, loaded into a pane.
    private func loadedPane(age: TimeInterval, html: String, snippet: String = "",
                            loading: Bool = false) async throws -> (ReadingPaneModel, MailStore) {
        let s = try MailStore()
        try await s.upsertThreads([Thread(id: "T")])
        try await s.upsertMessages([Message(id: "m1", threadId: "T", sender: "Example <no-reply@example.com>",
                                            subject: "Your account", snippet: snippet,
                                            internalDate: Date().addingTimeInterval(-age))])
        if !loading {
            try await s.setBody(MessageBody(messageId: "m1", html: html, plain: nil), messageID: "m1")
        }
        let model = ReadingPaneModel(store: s)
        await model.load(.thread("T"), accounts: [Account.migratedID], loadingBodies: loading ? ["m1"] : [])
        return (model, s)
    }

    /// I2: an old message's body is never parsed for sign-in words; a fresh one's is.
    func testOnlyAFreshMessagesBodyIsParsed() async throws {
        let html = "<p>Your sign-in code is 552019.</p>"
        let (old, _) = try await loadedPane(age: 20 * 60, html: html)
        XCTAssertNil(old.message("m1")?.loginWords, "a message past the window is not parsed")
        let (fresh, _) = try await loadedPane(age: 60, html: html)
        XCTAssertEqual(fresh.message("m1")?.loginWords?.text.contains("552019"), true)
    }

    /// I2, the fill-in path: a body that arrives for an old message is not parsed either.
    func testABodyFilledInForAnOldMessageIsNotParsed() async throws {
        let (model, s) = try await loadedPane(age: 20 * 60, html: "", loading: true)
        try await s.setBody(MessageBody(messageId: "m1", html: "<p>Your sign-in code is 552019.</p>", plain: nil), messageID: "m1")
        await model.fillBodies(["m1"], for: .thread("T"))
        XCTAssertNotEqual(model.message("m1")?.body, .loading, "the fixture must have filled the body")
        XCTAssertNil(model.message("m1")?.loginWords)
    }

    /// M4: the snippet holds code A unambiguously and the body has a later sentence with another code.
    /// Before this fix the row showed A (from the snippet) and the bar the body's own nearer "code 1234".
    /// Now both ask the subject, then the snippet, then the body, so they agree on A.
    func testTheRowAndTheBarAgreeWhenTheSnippetIsUnambiguous() async throws {
        let snippet = "Your verification code is 482913. It expires in 10 minutes."
        let html = "<p>\(snippet)</p><p>Questions? Reply with the code 1234 from your invoice.</p>"
        let (model, _) = try await loadedPane(age: 60, html: html, snippet: snippet)
        let summary = MessageSummary(accountId: Account.migratedID, id: "m1", threadId: "T", subject: "Your account",
                                     sender: "Example <no-reply@example.com>", snippet: snippet,
                                     date: Date().addingTimeInterval(-60), labelIds: ["INBOX"], hasAttachments: false)
        let row = MailListModel.makeRows([summary], suppress: [], userLabels: [:], now: Date()).first?.loginCode
        XCTAssertEqual(row, "482913")
        XCTAssertEqual(model.message("m1")?.loginOffer(now: Date())?.code, row, "the bar must agree with the row")
    }

    /// M4, the other half: a snippet with no code leaves the body's answer.
    func testTheBodyAnswersWhenTheSnippetHasNoCode() async throws {
        let (model, _) = try await loadedPane(age: 60, html: "<p>Hello.</p><p>Your sign-in code is 552019.</p>",
                                              snippet: "Hello.")
        XCTAssertEqual(model.message("m1")?.loginOffer(now: Date())?.code, "552019")
    }

    private func messageHeight(_ m: ReadingMessage) -> CGFloat {
        let view = MessageView(message: m, store: try! MailStore(), onCollapse: {}, onToggleStar: {}, menu: .none,
                               onLoadImages: {}, onAlwaysLoadImages: {}, onNotSpam: {},
                               onNewMessageTo: { _ in }, onSearchFor: { _ in }, onAttachmentAlert: { _ in })
            .environment(\.palette, Palette.light)
            .frame(width: 600)
        let host = NSHostingView(rootView: view)
        host.frame = NSRect(x: 0, y: 0, width: 600, height: 400)
        host.layoutSubtreeIfNeeded()
        return host.fittingSize.height
    }

    /// I1: an old message, and a fresh one with nothing to offer, are exactly as tall as a message with
    /// no sign-in context at all. Before the fix the empty TimelineView took the VStack's 8 pt spacing.
    func testNoBarLeavesNoGap() {
        let now = Date()
        func at(age: TimeInterval?, text: String) -> ReadingMessage {
            var m = ReadingMessage(id: "m1", accountId: Account.migratedID, sender: "Example",
                                   senderAddress: "no-reply@example.com", senderAddressDisplay: "no-reply@example.com",
                                   date: "", dateCompact: "", snippet: "", isUnread: true, isStarred: false,
                                   isSent: false, isDraft: false, isInTrash: false, to: [], cc: [], bcc: [],
                                   body: .plain(visible: text, quoted: nil), attachments: [], isInSpam: false,
                                   hasRemoteImages: false, imagePolicy: .embeddedOnly)
            if let age {
                m.loginContext = LoginCode.Context(subject: "Your account", senderAddress: "no-reply@example.com",
                                                   receivedAt: now.addingTimeInterval(-age), labels: ["INBOX"])
                m.loginWords = LoginCode.BodyWords(m.body)
            }
            return m
        }
        let code = "Your sign-in code is 552019."
        let none = messageHeight(at(age: nil, text: code))
        XCTAssertEqual(messageHeight(at(age: 20 * 60, text: code)), none, "an old message's code leaves a gap")
        XCTAssertEqual(messageHeight(at(age: 60, text: "Lunch on Friday?")), messageHeight(at(age: nil, text: "Lunch on Friday?")),
                       "a fresh message with no code leaves a gap")
        XCTAssertGreaterThan(messageHeight(at(age: 60, text: code)), none, "the fixture must be able to show a bar")
    }
}
