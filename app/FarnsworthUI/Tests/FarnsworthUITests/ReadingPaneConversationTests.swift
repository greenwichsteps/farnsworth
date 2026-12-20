import XCTest
@testable import FarnsworthUI
import MailStore

/// The reading model behind the GRE-447 conversation view.
@MainActor
final class ReadingPaneConversationTests: XCTestCase {
    private func store(messages count: Int = 1) async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertLabels([Label(id: "INBOX", name: "INBOX", type: "system"),
                                  Label(id: "UNREAD", name: "UNREAD", type: "system"),
                                  Label(id: "STARRED", name: "STARRED", type: "system"),
                                  Label(id: "SENT", name: "SENT", type: "system"),
                                  Label(id: "L1", name: "Mercury", type: "user")])
        try await s.upsertThreads([Thread(id: "T")])
        for i in 0..<count {
            try await s.upsertMessages([Message(id: "m\(i)", threadId: "T", sender: "a@x.com", subject: "S",
                                                snippet: "snip", internalDate: Date(timeIntervalSince1970: Double(i + 1)))])
            try await s.setBody(MessageBody(messageId: "m\(i)", html: nil, plain: "body \(i)"), messageID: "m\(i)")
        }
        return s
    }

    func testLoadBuildsRecipientsTheSentFlagAndTheFullDate() async throws {
        let s = try await store(messages: 0)
        let sentAt = Date(timeIntervalSince1970: 1_788_000_000)
        try await s.upsertMessages([Message(id: "m0", threadId: "T", sender: "Jane Doe <Jane.Doe@Example.com>",
                                            toRecipients: "\"Doe, John\" <j@x.com>, plain@y.com",
                                            cc: "c@z.com", subject: "S", internalDate: sentAt)])
        try await s.upsertMessageLabels([MessageLabel(messageId: "m0", labelId: "SENT")])
        let model = ReadingPaneModel(store: s)

        await model.load(.thread("T"), accounts: [Account.migratedID])

        let m = try XCTUnwrap(model.messages.first)
        XCTAssertEqual(m.sender, "Jane Doe")
        XCTAssertEqual(m.senderAddress, "jane.doe@example.com")
        XCTAssertEqual(m.to.map(\.name), ["Doe, John", "plain@y.com"],
                       "a quoted comma is one recipient, not two")
        XCTAssertEqual(m.to.map(\.address), ["j@x.com", "plain@y.com"],
                       "and each carries the address its token acts on (GRE-483)")
        XCTAssertEqual(m.cc.map(\.address), ["c@z.com"])
        XCTAssertEqual(m.bcc, [])
        XCTAssertTrue(m.isSent, "decided by Gmail's SENT label")
        XCTAssertEqual(m.date, ConversationDate.format(sentAt), "the full timestamp, not RelativeDate")
    }

    func testLoadDecodesHTMLEntitiesInTheSnippet() async throws {
        // Gmail's snippet is HTML-escaped; the collapsed row showed `Let&#39;s go` (ruling R17: decode at
        // display, not at ingest).
        let s = try await store(messages: 0)
        try await s.upsertMessages([Message(id: "m0", threadId: "T", sender: "a@x.com", subject: "S",
                                            snippet: "Let&#39;s go", internalDate: Date(timeIntervalSince1970: 1))])
        let model = ReadingPaneModel(store: s)

        await model.load(.thread("T"), accounts: [Account.migratedID])

        XCTAssertEqual(try XCTUnwrap(model.messages.first).snippet, "Let's go")
    }

    func testChipsShowInboxFirstThenUserLabelsByNameAndNothingElse() {
        let labels = [Label(id: "INBOX", name: "INBOX", type: "system"),
                      Label(id: "CATEGORY_UPDATES", name: "CATEGORY_UPDATES", type: "system"),
                      Label(id: "L1", name: "mercury", type: "user"),
                      Label(id: "L2", name: "Apollo", type: "user"),
                      Label(id: "L3", name: "Unused", type: "user")]
        let ids: Set<String> = ["L1", "UNREAD", "STARRED", "SENT", "CATEGORY_UPDATES", "L2", "INBOX"]

        let chips = ReadingPaneModel.chips(labelIDs: ids, labels: labels)

        XCTAssertEqual(chips, [LabelChip(id: "INBOX", name: "Inbox"),
                               LabelChip(id: "L2", name: "Apollo"),
                               LabelChip(id: "L1", name: "mercury")],
                       "case-insensitive by name; L3 is not on the thread; system labels are excluded")
    }

    /// The chip beside the subject shows the label's own colour (founder, 2026-09-23). Inbox stays
    /// neutral: it is a mailbox, Gmail gives it no colour, and colouring it would make a mailbox look
    /// like a label.
    func testAUserLabelsChipCarriesItsGmailColourAndInboxCarriesNone() {
        let labels = [Label(id: "INBOX", name: "INBOX", type: "system"),
                      Label(id: "L1", name: "Mercury", type: "user", bgColor: "#8e63ce"),
                      Label(id: "L2", name: "Uncoloured", type: "user")]

        let chips = ReadingPaneModel.chips(labelIDs: ["INBOX", "L1", "L2"], labels: labels)

        XCTAssertEqual(chips.map(\.colorHex), [nil, "#8e63ce", nil])
    }

    func testLoadPopulatesTheChips() async throws {
        let s = try await store()
        try await s.upsertMessageLabels([MessageLabel(messageId: "m0", labelId: "INBOX"),
                                         MessageLabel(messageId: "m0", labelId: "L1")])
        let model = ReadingPaneModel(store: s)

        await model.load(.thread("T"), accounts: [Account.migratedID])

        XCTAssertEqual(model.labelChips.map(\.id), ["INBOX", "L1"])
    }

    func testReloadThreadStateUpdatesStarsAndChipsWithoutTouchingWhatIsOpenOrRevealed() async throws {
        let s = try await store(messages: 5)
        try await s.upsertMessageLabels([MessageLabel(messageId: "m0", labelId: "L1")])
        let model = ReadingPaneModel(store: s)
        await model.load(.thread("T"), accounts: [Account.migratedID])
        model.toggleExpanded("m0")
        model.reveal(["m1", "m2"])
        let expandedBefore = model.expanded
        let revealedBefore = model.revealed

        try await s.toggleLabel(messageID: "m3", labelID: "STARRED")
        try await s.applyLabelChange(threadID: "T", add: ["INBOX"], remove: ["L1"])
        await model.reloadThreadState()

        XCTAssertEqual(model.message("m3")?.isStarred, true)
        XCTAssertEqual(model.labelChips.map(\.id), ["INBOX"])
        XCTAssertEqual(model.expanded, expandedBefore, "a refresh must not open or close anything")
        XCTAssertEqual(model.revealed, revealedBefore, "a refresh must not re-fold anything")
    }

    func testExpandAllRevealsEverythingAndCollapseAllRestoresTheFold() async throws {
        let s = try await store(messages: 5)
        let model = ReadingPaneModel(store: s)
        await model.load(.thread("T"), accounts: [Account.migratedID])
        XCTAssertTrue(model.layoutItems.contains(where: \.isFold))

        model.setAllExpanded(true)
        XCTAssertFalse(model.layoutItems.contains(where: \.isFold))
        XCTAssertTrue(model.allExpanded)

        model.setAllExpanded(false)
        XCTAssertEqual(model.layoutItems, [.collapsed("m0"), .fold(["m1", "m2"]), .collapsed("m3"), .collapsed("m4")])
        XCTAssertFalse(model.allExpanded)
    }

    func testRevealingAFoldShowsItsMessages() async throws {
        let s = try await store(messages: 5)
        let model = ReadingPaneModel(store: s)
        await model.load(.thread("T"), accounts: [Account.migratedID])

        model.reveal(["m1", "m2"])

        XCTAssertEqual(model.layoutItems, [.collapsed("m0"), .collapsed("m1"), .collapsed("m2"),
                                           .collapsed("m3"), .expanded("m4")])
    }

    // MARK: - one message on its own (GRE-448 §8.3)

    func testLoadingAMessageShowsThatMessageAloneWithNothingToFold() async throws {
        // Fails if `.message` loads the thread (five messages and a fold) or reads thread-level chips.
        let s = try await store(messages: 5)
        try await s.upsertMessages([Message(id: "m2", threadId: "T", sender: "a@x.com", subject: "Only m2",
                                            snippet: "snip", internalDate: Date(timeIntervalSince1970: 3))])
        try await s.upsertMessageLabels([MessageLabel(messageId: "m0", labelId: "INBOX"),
                                         MessageLabel(messageId: "m2", labelId: "L1")])
        let model = ReadingPaneModel(store: s)
        await model.load(.thread("T"), accounts: [Account.migratedID])
        XCTAssertFalse(model.isSingleMessage)

        await model.load(.message("m2"), accounts: [Account.migratedID])

        XCTAssertEqual(model.target, .message("m2"))
        XCTAssertTrue(model.isSingleMessage)
        XCTAssertEqual(model.messages.map(\.id), ["m2"])
        XCTAssertEqual(model.subject, "Only m2", "the message's own subject, not the thread's oldest")
        XCTAssertEqual(model.labelChips.map(\.id), ["L1"], "m0's Inbox belongs to the thread, not to m2")
        XCTAssertEqual(model.expanded, ["m2"])
        XCTAssertTrue(model.revealed.isEmpty)
        XCTAssertEqual(model.layoutItems, [.expanded("m2")])
        XCTAssertTrue(model.allExpanded)
    }

    func testAMessageTakesItsFlagsFromItselfNotItsThread() async throws {
        // Fails if the message path passes the thread's unread/starred/sent sets to `makeMessage`.
        let s = try await store(messages: 2)
        try await s.upsertMessageLabels([MessageLabel(messageId: "m0", labelId: "STARRED"),
                                         MessageLabel(messageId: "m0", labelId: "UNREAD"),
                                         MessageLabel(messageId: "m1", labelId: "SENT")])
        let model = ReadingPaneModel(store: s)

        await model.load(.message("m1"), accounts: [Account.migratedID])

        let m = try XCTUnwrap(model.messages.first)
        XCTAssertFalse(m.isStarred, "m0's star is not m1's")
        XCTAssertFalse(m.isUnread, "m0's unread is not m1's")
        XCTAssertTrue(m.isSent)
    }

    func testRefreshingAMessageReReadsThatMessageOnly() async throws {
        // Fails if `reloadThreadState` uses the thread-scoped queries for a `.message` target: the
        // sibling's label would appear as a chip.
        let s = try await store(messages: 2)
        let model = ReadingPaneModel(store: s)
        await model.load(.message("m1"), accounts: [Account.migratedID])

        try await s.toggleLabel(messageID: "m0", labelID: "STARRED")
        try await s.upsertMessageLabels([MessageLabel(messageId: "m0", labelId: "L1")])
        await model.reloadThreadState()
        XCTAssertEqual(model.messages.first?.isStarred, false, "a sibling's star must not light this message")
        XCTAssertTrue(model.labelChips.isEmpty, "nor may a sibling's label")

        try await s.toggleLabel(messageID: "m1", labelID: "STARRED")
        await model.reloadThreadState()
        XCTAssertEqual(model.messages.first?.isStarred, true)
    }
}
