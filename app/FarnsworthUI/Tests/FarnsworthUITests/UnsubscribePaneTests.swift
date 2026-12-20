import XCTest
@testable import FarnsworthUI
import MailStore

/// GRE-574: which open messages offer Unsubscribe.
@MainActor
final class UnsubscribePaneTests: XCTestCase {
    static let header = "<https://list.example/u>, <mailto:u@list.example>"
    static let post = "List-Unsubscribe=One-Click"

    private func pane(labels: [String], header: String? = header) async throws -> ReadingPaneModel {
        let s = try MailStore()
        try await s.upsertLabels(["INBOX", "SPAM", "SENT", "DRAFT"].map { Label(id: $0, name: $0, type: "system") })
        try await s.upsertThreads([Thread(id: "T")])
        try await s.upsertMessages([Message(id: "m1", threadId: "T", sender: "News <news@list.example>", subject: "S",
                                            internalDate: Date(timeIntervalSince1970: 1),
                                            listUnsubscribeHeader: header, listUnsubscribePostHeader: Self.post)])
        try await s.upsertMessageLabels(labels.map { MessageLabel(messageId: "m1", labelId: $0) })
        let model = ReadingPaneModel(store: s)
        await model.load(.thread("T"), accounts: [Account.migratedID])
        return model
    }

    func testAListMessageOffersIt() async throws {
        let model = try await pane(labels: ["INBOX"])
        let offer = try XCTUnwrap(model.messages.first?.unsubscribe)
        XCTAssertEqual(offer.best, .oneClick(URL(string: "https://list.example/u")!))
        XCTAssertTrue(UnsubscribeBar.isShown(for: try XCTUnwrap(model.messages.first)))
    }

    /// Founder, 2026-11-06: unsubscribing from spam confirms the address to the spammer.
    func testNothingInSpamOffersIt() async throws {
        let model = try await pane(labels: ["SPAM"])
        XCTAssertNil(model.messages.first?.unsubscribe)
        XCTAssertFalse(UnsubscribeBar.isShown(for: try XCTUnwrap(model.messages.first)))
    }

    func testYourOwnSentOrDraftMailDoesNotOfferIt() async throws {
        let sent = try await pane(labels: ["SENT"])
        XCTAssertNil(sent.messages.first?.unsubscribe)
        let draft = try await pane(labels: ["DRAFT"])
        XCTAssertNil(draft.messages.first?.unsubscribe)
    }

    func testAMessageWithoutTheHeaderDoesNotOfferIt() async throws {
        let none = try await pane(labels: ["INBOX"], header: "")
        XCTAssertNil(none.messages.first?.unsubscribe)
        let uncaptured = try await pane(labels: ["INBOX"], header: nil)
        XCTAssertNil(uncaptured.messages.first?.unsubscribe)
    }

    /// Review M4: an older newsletter opened before its body was stored. The download captures the
    /// header and stores the body; the bar comes with the body (`fillBodies`), no refresh needed.
    func testAHeaderCapturedWithTheBodyShowsWhenTheBodyFills() async throws {
        let s = try MailStore()
        try await s.upsertLabels([Label(id: "INBOX", name: "INBOX", type: "system")])
        try await s.upsertThreads([Thread(id: "T")])
        try await s.upsertMessages([Message(id: "m1", threadId: "T", sender: "n@list.example", subject: "S",
                                            internalDate: Date(timeIntervalSince1970: 1))])
        try await s.upsertMessageLabels([MessageLabel(messageId: "m1", labelId: "INBOX")])
        let model = ReadingPaneModel(store: s)
        await model.load(.thread("T"), accounts: [Account.migratedID], loadingBodies: ["m1"])
        XCTAssertNil(model.messages.first?.unsubscribe)

        try await s.captureListUnsubscribe(messageID: "m1", accountId: Account.migratedID,
                                           listUnsubscribe: "<mailto:u@list.example>", post: "")
        try await s.setBody(MessageBody(messageId: "m1", plain: "hi"), messageID: "m1")
        await model.fillBodies(["m1"], for: .thread("T"))
        XCTAssertEqual(model.messages.first?.unsubscribe?.email?.to, "u@list.example")
    }

    /// Mail synced before this build: the header is captured when the message is opened, and the open
    /// pane shows the offer on its next refresh (the stored row changed).
    func testAHeaderCapturedOnOpenShowsOnRefresh() async throws {
        let s = try MailStore()
        try await s.upsertLabels([Label(id: "INBOX", name: "INBOX", type: "system")])
        try await s.upsertThreads([Thread(id: "T")])
        try await s.upsertMessages([Message(id: "m1", threadId: "T", sender: "n@list.example", subject: "S",
                                            internalDate: Date(timeIntervalSince1970: 1))])
        try await s.upsertMessageLabels([MessageLabel(messageId: "m1", labelId: "INBOX")])
        try await s.setBody(MessageBody(messageId: "m1", plain: "hi"), messageID: "m1")
        let model = ReadingPaneModel(store: s)
        await model.load(.thread("T"), accounts: [Account.migratedID])
        XCTAssertNil(model.messages.first?.unsubscribe)

        try await s.captureListUnsubscribe(messageID: "m1", accountId: Account.migratedID,
                                           listUnsubscribe: "<mailto:u@list.example>", post: "")
        await model.refreshMessages()
        XCTAssertEqual(model.messages.first?.unsubscribe?.email?.to, "u@list.example")
    }
}
