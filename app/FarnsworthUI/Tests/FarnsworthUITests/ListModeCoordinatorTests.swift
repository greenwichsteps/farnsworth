import XCTest
import Observation
@testable import FarnsworthUI
import MailStore

/// Switching between conversations and messages (GRE-448 §5.4, §5.5, §7.5, §8.2).
@MainActor
final class ListModeCoordinatorTests: XCTestCase {
    /// Inbox thread t1 holds an older m1 and a newer m2; Inbox thread t2 holds m3, the newest of all.
    /// Every message has a body, so opening one never waits on a fetch.
    private func store() async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertLabels([Label(id: "INBOX", name: "INBOX", type: "system"),
                                  Label(id: "UNREAD", name: "UNREAD", type: "system")])
        try await s.upsertThreads([Thread(id: "t1"), Thread(id: "t2")])
        try await s.upsertMessages([
            Message(id: "m1", threadId: "t1", sender: "a@b.com", subject: "S",
                    internalDate: Date(timeIntervalSince1970: 1)),
            Message(id: "m2", threadId: "t1", sender: "c@d.com", subject: "S",
                    internalDate: Date(timeIntervalSince1970: 2)),
            Message(id: "m3", threadId: "t2", sender: "e@f.com", subject: "T",
                    internalDate: Date(timeIntervalSince1970: 3)),
        ])
        for id in ["m1", "m2", "m3"] {
            try await s.upsertMessageLabels([MessageLabel(messageId: id, labelId: "INBOX")])
            try await s.setBody(MessageBody(messageId: id, html: nil, plain: id), messageID: id)
        }
        return s
    }

    func testSwitchingToMessagesSelectsTheOpenThreadsNewestMessage() async throws {
        // Fails if the selection is not mapped (it would stay `.thread("t1")`, which has no row).
        let c = MailboxCoordinator(store: try await store())
        await c.start()
        await c.select(.thread("t1"))

        await c.setListMode(.messages)

        XCTAssertEqual(c.listMode, .messages)
        XCTAssertEqual(c.list.rows.map(\.id), [.message("m3"), .message("m2"), .message("m1")])
        XCTAssertEqual(c.selectedTarget, .message("m2"), "the thread's newest message")
        XCTAssertEqual(c.reading.target, .message("m2"))
        XCTAssertEqual(c.reading.messages.map(\.id), ["m2"])
    }

    func testSwitchingToConversationsSelectsTheOpenMessagesThreadWithoutMarkingItRead() async throws {
        // Fails if the switch opens the row through `loadOpened`, which marks t1 read because m2 is
        // unread. Switching modes opens nothing new, so it must not write to Gmail.
        let s = try await store()
        try await s.upsertMessageLabels([MessageLabel(messageId: "m2", labelId: "UNREAD")])
        let c = MailboxCoordinator(store: s)
        await c.start()
        await c.setListMode(.messages)
        await c.select(.message("m1"))

        await c.setListMode(.conversations)

        XCTAssertEqual(c.selectedTarget, .thread("t1"))
        XCTAssertEqual(c.reading.target, .thread("t1"))
        XCTAssertEqual(c.reading.messages.map(\.id), ["m1", "m2"])
        let pending = try await s.pendingMutations()
        XCTAssertTrue(pending.isEmpty, "a mode switch queued \(pending.count) mutation(s)")
    }

    func testAListDeselectCausedByTheSwitchDoesNotLoseTheMappedSelection() async throws {
        // A macOS List can write nil when its rows are replaced under a selection none of them match. The
        // test stands in for the List by issuing that deselect the moment the conversation rows land.
        // Fails if the switch awaits anything between the new rows landing and the selection moving, or
        // leaves that deselect pending: it then clears the selection and the pane (final review, I1).
        let c = MailboxCoordinator(store: try await store())
        await c.start()
        await c.setListMode(.messages)
        await c.select(.message("m1"))
        withObservationTracking { _ = c.list.rows } onChange: {
            MainActor.assumeIsolated { c.requestDeselectFromList() }
        }

        await c.setListMode(.conversations)
        await c.deselectTask?.value

        XCTAssertEqual(c.selectedTarget, .thread("t1"))
        XCTAssertEqual(c.reading.target, .thread("t1"))
    }

    func testSwitchingToConversationsMapsAMessageTheStoreNoLongerHas() async throws {
        // A sync deleted m1 and the list has not reloaded since, so m1's row is still the selection, and
        // that row names its conversation. Fails if the switch asks the store for m1's thread instead:
        // the store no longer has m1, so a selection whose thread still has a row would clear.
        let s = try await store()
        let c = MailboxCoordinator(store: s)
        await c.start()
        await c.setListMode(.messages)
        await c.select(.message("m1"))
        try await s.deleteMessages(ids: ["m1"])

        await c.setListMode(.conversations)

        XCTAssertEqual(c.selectedTarget, .thread("t1"))
        XCTAssertEqual(c.reading.messages.map(\.id), ["m2"])
    }

    func testSwitchingToConversationsMapsAMessageWhoseRowHasGone() async throws {
        // m1 was archived in Gmail web and a refresh dropped its row, so no row names its conversation and
        // the switch has to ask the store. Fails if that fallback is missing: t1 still has a row (m2 is in
        // the Inbox), yet the selection would clear.
        let s = try await store()
        let c = MailboxCoordinator(store: s)
        await c.start()
        await c.setListMode(.messages)
        await c.select(.message("m1"))
        try await s.replaceMessageLabels(forMessageIDs: ["m1"], with: [])
        await c.refresh()
        XCTAssertFalse(c.list.rows.contains { $0.id == .message("m1") }, "precondition: m1's row is gone")
        XCTAssertEqual(c.selectedTarget, .message("m1"), "precondition: m1 is still selected")

        await c.setListMode(.conversations)

        XCTAssertEqual(c.selectedTarget, .thread("t1"))
        XCTAssertEqual(c.reading.target, .thread("t1"))
    }

    func testSwitchingClearsTheSelectionWhenNothingMaps() async throws {
        // Fails if an unmapped selection is left in place: a target with no row and a stale pane.
        let s = try await store()
        let c = MailboxCoordinator(store: s)
        await c.start()
        await c.select(.thread("t1"))
        // Archived in Gmail web and synced into the store; the list has not reloaded since.
        try await s.replaceMessageLabels(forMessageIDs: ["m1", "m2"], with: [])

        await c.setListMode(.messages)

        XCTAssertEqual(c.list.rows.map(\.id), [.message("m3")])
        XCTAssertNil(c.selectedTarget)
        XCTAssertTrue(c.reading.messages.isEmpty)
    }

    func testSwitchingReloadsTheBadges() async throws {
        // Fails if `setListMode` does not push the mode into `SidebarModel` and reload it.
        let s = try await store()
        try await s.upsertMessageLabels([MessageLabel(messageId: "m1", labelId: "UNREAD"),
                                         MessageLabel(messageId: "m2", labelId: "UNREAD")])
        let c = MailboxCoordinator(store: s)
        await c.start()
        XCTAssertEqual(c.sidebar.unread["INBOX"], 1, "one unread conversation")

        await c.setListMode(.messages)

        XCTAssertEqual(c.sidebar.unread["INBOX"], 2, "two unread messages")
    }

    func testSettingTheCurrentModeDoesNothing() async throws {
        // Fails without the early return: the reload would pick up t9, which arrived after the last load.
        let s = try await store()
        let c = MailboxCoordinator(store: s)
        await c.start()
        await c.select(.thread("t1"))
        try await s.upsertThreads([Thread(id: "t9")])
        try await s.upsertMessages([Message(id: "m9", threadId: "t9", subject: "New",
                                            internalDate: Date(timeIntervalSince1970: 9))])
        try await s.upsertMessageLabels([MessageLabel(messageId: "m9", labelId: "INBOX")])

        await c.setListMode(.conversations)

        XCTAssertEqual(c.list.rows.map(\.id), [.thread("t2"), .thread("t1")], "no reload happened")
        XCTAssertEqual(c.selectedTarget, .thread("t1"))
    }

    func testArchivingTheOpenMessageOpensTheNextAndLeavesItsSibling() async throws {
        // Fails if `applyStoreChange` compares anything but the full target (a thread id would not match).
        let c = MailboxCoordinator(store: try await store())
        await c.start()
        await c.setListMode(.messages)
        await c.select(.message("m2"))
        XCTAssertFalse(c.reading.messages.isEmpty, "precondition")

        await c.archive(.message("m2"))
        await c.openSuccessorTask?.value

        XCTAssertEqual(c.selectedTarget, .message("m1"), "the row below opens")
        XCTAssertEqual(c.reading.target, .message("m1"))
        XCTAssertFalse(c.reading.messages.contains { $0.id == "m2" })
        XCTAssertEqual(c.list.rows.map(\.id), [.message("m3"), .message("m1")], "m1 stays in the Inbox")
    }

    /// GRE-479 reversed this. It used to assert that a Drafts row in message mode opened compose and
    /// never the pane; now every row selects, and the draft's own row inside the pane is what opens
    /// compose. What the test still earns its keep for is the row IDENTITY: a message row must target
    /// `.message(dM)`, not its thread, which is the GRE-448 invariant this file exists to protect.
    func testADraftRowTargetsItsMessageAndOpensThePaneInMessageMode() async throws {
        let s = try await store()
        try await s.upsertLabels([Label(id: "DRAFT", name: "DRAFT", type: "system")])
        try await s.upsertThreads([Thread(id: "dT")])
        try await s.upsertMessages([Message(id: "dM", threadId: "dT", subject: "Draft")])
        try await s.upsertMessageLabels([MessageLabel(messageId: "dM", labelId: "DRAFT")])
        let c = MailboxCoordinator(store: s)
        await c.start()
        await c.setListMode(.messages)
        await c.select(item: .systemLabel(id: "DRAFT", name: "Drafts"))
        let row = try XCTUnwrap(c.list.rows.first)
        XCTAssertEqual(row.id, .message("dM"))

        await c.select(row.id)

        XCTAssertNil(c.composeIntent, "the click itself no longer presents compose (GRE-479)")
        XCTAssertEqual(c.selectedTarget, .message("dM"), "the message, never its thread")
        XCTAssertEqual(c.reading.messages.map(\.id), ["dM"])
    }

    func testExpandAllIsUnavailableInMessageMode() async throws {
        // Fails if the View menu gates only on an empty pane, as it did before GRE-448.
        let c = MailboxCoordinator(store: try await store())
        await c.start()
        await c.select(.thread("t1"))
        XCTAssertTrue(c.canExpandAllConversations)

        await c.setListMode(.messages)

        XCTAssertFalse(c.reading.messages.isEmpty, "a message is open")
        XCTAssertFalse(c.canExpandAllConversations)
    }
}
