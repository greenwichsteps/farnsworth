import XCTest
@testable import FarnsworthUI
import MailStore

/// Settings > Viewing (founder, 2026-12-01, after another Mac mail app): what opens after the open message is
/// archived or deleted, and which end of a conversation is on top.
@MainActor
final class ViewingSettingsTests: XCTestCase {
    // MARK: what opens next

    func testTheNextSelectionSettingKeepsItsKeyAndDefault() {
        XCTAssertEqual(NextSelection.storageKey, "nextSelection", "renaming it resets everyone's choice")
        XCTAssertEqual(NextSelection.defaultValue, .below, "what the app always did")
        XCTAssertEqual(NextSelection.allCases.map(\.rawValue), ["below", "above", "none"])
    }

    func testAboveOpensTheRowAboveElseTheRowBelow() {
        let rows: [MailTarget] = [.thread("a"), .thread("b"), .thread("c"), .thread("d")]
        func next(_ removed: Set<MailTarget>) -> MailTarget? {
            MailboxCoordinator.successor(removing: removed, in: rows, toward: .above)
        }
        XCTAssertEqual(next([.thread("c")]), .thread("b"))
        XCTAssertEqual(next([.thread("a")]), .thread("b"), "the first row: go down")
        XCTAssertEqual(next([.thread("b"), .thread("c")]), .thread("a"), "a block: the row before the whole block")
        XCTAssertNil(next(Set(rows)), "nothing left")
    }

    func testNoneOpensNothing() {
        let rows: [MailTarget] = [.thread("a"), .thread("b"), .thread("c")]
        XCTAssertNil(MailboxCoordinator.successor(removing: [.thread("b")], in: rows, toward: .none))
    }

    func testBelowIsTheRuleItAlwaysWas() {
        let rows: [MailTarget] = [.thread("a"), .thread("b"), .thread("c")]
        XCTAssertEqual(MailboxCoordinator.successor(removing: [.thread("b")], in: rows, toward: .below), .thread("c"))
        XCTAssertEqual(MailboxCoordinator.successor(removing: [.thread("c")], in: rows, toward: .below), .thread("b"))
    }

    /// Three Inbox conversations; the list shows them newest first: t3, t2, t1.
    private func coordinator() async throws -> MailboxCoordinator {
        let s = try MailStore()
        try await s.upsertLabels(["INBOX", "TRASH"].map { Label(id: $0, name: $0, type: "system") })
        for i in 1...3 {
            try await s.upsertThreads([Thread(id: "t\(i)")])
            try await s.upsertMessages([Message(id: "m\(i)", threadId: "t\(i)", sender: "s\(i)@x.com",
                                                subject: "S\(i)", snippet: "", internalDate: Date(timeIntervalSince1970: Double(i)))])
            try await s.upsertMessageLabels([MessageLabel(messageId: "m\(i)", labelId: "INBOX")])
            try await s.setBody(MessageBody(messageId: "m\(i)", html: nil, plain: "body \(i)"), messageID: "m\(i)")
        }
        let c = MailboxCoordinator(store: s)
        await c.start()
        XCTAssertEqual(c.list.rows.map(\.id), [MailTarget.thread("t3"), .thread("t2"), .thread("t1")])
        return c
    }

    func testArchivingWithAboveOpensTheRowAbove() async throws {
        let c = try await coordinator()
        c.nextSelection = .above
        await c.select(.thread("t2"))
        await c.archive(.thread("t2"))
        await c.openSuccessorTask?.value
        XCTAssertEqual(c.selectedTargets, [.thread("t3")])
        XCTAssertEqual(c.reading.target, .thread("t3"))
    }

    func testArchivingWithNoneLeavesThePaneEmpty() async throws {
        let c = try await coordinator()
        c.nextSelection = .none
        await c.select(.thread("t2"))
        await c.archive(.thread("t2"))
        await c.openSuccessorTask?.value
        XCTAssertEqual(c.selectedTargets, [])
        XCTAssertNil(c.reading.target)
    }

    // MARK: conversation order

    func testTheConversationOrderSettingKeepsItsKeyAndDefault() {
        XCTAssertEqual(ConversationOrder.storageKey, "conversationOrder")
        XCTAssertEqual(ConversationOrder.defaultValue, .oldestFirst, "Gmail's order, and what the app always did")
    }

    private func conversation(_ count: Int) async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertLabels([Label(id: "INBOX", name: "INBOX", type: "system")])
        try await s.upsertThreads([Thread(id: "T")])
        for i in 0..<count {
            try await s.upsertMessages([Message(id: "m\(i)", threadId: "T", sender: "a@x.com", subject: "S",
                                                snippet: "", internalDate: Date(timeIntervalSince1970: Double(i + 1)))])
            try await s.setBody(MessageBody(messageId: "m\(i)", html: nil, plain: "body \(i)"), messageID: "m\(i)")
        }
        return s
    }

    func testNewestFirstDrawsTheSameRowsUpsideDown() async throws {
        let model = ReadingPaneModel(store: try await conversation(5))
        model.conversationOrder = .newestFirst
        await model.load(.thread("T"), accounts: [Account.migratedID])
        model.setAllExpanded(false)
        // The fold is still the run of older read messages; only which end is on top changes.
        XCTAssertEqual(model.layoutItems, [.collapsed("m4"), .collapsed("m3"), .fold(["m1", "m2"]), .collapsed("m0")])
        XCTAssertEqual(model.messages.map(\.id), ["m0", "m1", "m2", "m3", "m4"],
                       "the messages stay oldest first: Reply still answers the newest")
    }

    func testOldestFirstIsUnchanged() async throws {
        let model = ReadingPaneModel(store: try await conversation(5))
        model.conversationOrder = .oldestFirst
        await model.load(.thread("T"), accounts: [Account.migratedID])
        model.setAllExpanded(false)
        XCTAssertEqual(model.layoutItems, [.collapsed("m0"), .fold(["m1", "m2"]), .collapsed("m3"), .collapsed("m4")])
    }

    /// The pane opens on the newest message: at the bottom oldest first, at the top newest first, where
    /// the anchor is the top of the conversation so the subject stays in view.
    func testThePaneOpensOnTheNewestMessageEitherWay() async throws {
        let model = ReadingPaneModel(store: try await conversation(3))
        await model.load(.thread("T"), accounts: [Account.migratedID])
        model.conversationOrder = .oldestFirst
        XCTAssertEqual(model.newestItemID, "m2")
        XCTAssertEqual(model.openingAnchorID, "m2")
        model.conversationOrder = .newestFirst
        XCTAssertEqual(model.newestItemID, "m2")
        XCTAssertEqual(model.openingAnchorID, ReadingPaneModel.conversationTopID)
    }

    func testAnEmptyPaneHasNoOpeningAnchor() {
        let model = ReadingPaneModel(store: try! MailStore())
        model.conversationOrder = .newestFirst
        XCTAssertNil(model.openingAnchorID)
    }
}

/// Settings > Accounts > Vacation (founder, 2026-12-01): picking another account in the list throws
/// the responder's unsaved edits away, so it asks first, as the Vacation tab's own list did.
@MainActor
final class AccountsVacationMoveTests: XCTestCase {
    private struct Responder: VacationResponding {
        func get(accountId: String) async throws -> VacationAutoReply { VacationAutoReply(subject: "Away") }
        func update(_ reply: VacationAutoReply, accountId: String) async throws -> VacationAutoReply { reply }
    }

    func testAMoveWithNoEditsJustMoves() async {
        let model = VacationModel()
        await model.selectAccount("a", from: Responder())
        XCTAssertEqual(AccountsSettingsPane.move(from: "a", to: "b", vacation: model), .move)
        XCTAssertEqual(AccountsSettingsPane.move(from: "a", to: "b", vacation: nil), .move)
        XCTAssertEqual(AccountsSettingsPane.move(from: "a", to: "a", vacation: model), .stay)
    }

    func testUnsavedEditsAskFirst() async {
        let model = VacationModel()
        await model.selectAccount("a", from: Responder())
        model.draft.subject = "Out until Monday"
        XCTAssertTrue(model.hasUnsavedChanges)
        XCTAssertEqual(AccountsSettingsPane.move(from: "a", to: "b", vacation: model), .ask)
    }

    /// Edits belong to the account the responder holds; leaving another account loses nothing.
    func testEditsForAnotherAccountDoNotAsk() async {
        let model = VacationModel()
        await model.selectAccount("a", from: Responder())
        model.draft.subject = "Out until Monday"
        XCTAssertEqual(AccountsSettingsPane.move(from: "c", to: "b", vacation: model), .move)
    }
}

/// Settings > Signatures shows each address's signature as text (founder, 2026-12-01: "am i not
/// supposed to be able to see the actual signatures?"). Text, not HTML: no web view, so no remote
/// image in a signature loads just because Settings opened.
final class SignaturePreviewTests: XCTestCase {
    func testLinesBreaksAndEntitiesBecomeText() {
        let html = "<div><b>Lee Wang</b></div><div>Greenwich&nbsp;Steps &amp; Co<br>San Francisco</div>"
        XCTAssertEqual(SignatureChoice.previewText(html), "Lee Wang\nGreenwich Steps & Co\nSan Francisco")
    }

    func testNoSignatureIsNil() {
        XCTAssertNil(SignatureChoice.previewText(nil))
        XCTAssertNil(SignatureChoice.previewText("  "))
        XCTAssertNil(SignatureChoice.previewText("<div><br></div>"), "markup with no words is no signature")
    }

    func testImagesAndStylesLeaveNoText() {
        let html = "<style>p{color:red}</style><p>Lee</p><img src=\"https://x.example/logo.png\" alt=\"logo\">"
        XCTAssertEqual(SignatureChoice.previewText(html), "Lee")
    }

    func testRunsOfBlankLinesCollapse() {
        XCTAssertEqual(SignatureChoice.previewText("<p>A</p><p></p><p></p><p>B</p>"), "A\nB")
    }
}

final class SignaturePreviewEntityTests: XCTestCase {
    func testNumericEntitiesDecode() {
        XCTAssertEqual(SignatureChoice.previewText("Lee&#8217;s desk"), "Lee\u{2019}s desk")
    }
}
