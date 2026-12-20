import XCTest
@testable import FarnsworthUI
import MailStore

/// Coordinator behaviour the GRE-447 conversation view adds.
@MainActor
final class ConversationCoordinatorTests: XCTestCase {
    private func seeded() async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertLabels([Label(id: "INBOX", name: "INBOX", type: "system"),
                                  Label(id: "STARRED", name: "STARRED", type: "system"),
                                  Label(id: "L1", name: "Mercury", type: "user")])
        try await s.upsertThreads([Thread(id: "t1")])
        try await s.upsertMessages([Message(id: "m1", threadId: "t1", sender: "a@b.com", subject: "S",
                                            internalDate: Date(timeIntervalSince1970: 1))])
        try await s.upsertMessageLabels([MessageLabel(messageId: "m1", labelId: "INBOX"),
                                         MessageLabel(messageId: "m1", labelId: "L1")])
        try await s.setBody(MessageBody(messageId: "m1", html: nil, plain: "body"), messageID: "m1")
        return s
    }

    func testRemovingAUserLabelChipRemovesTheLabelAndTheChip() async throws {
        let s = try await seeded()
        let c = MailboxCoordinator(store: s)
        await c.start()
        await c.select(.thread("t1"))
        XCTAssertEqual(c.reading.labelChips.map(\.id), ["INBOX", "L1"])

        await c.removeLabel(.thread("t1"), labelID: "L1")

        let labels = try await s.labelIDs(inThread: "t1")
        XCTAssertFalse(labels.contains("L1"))
        XCTAssertEqual(c.reading.labelChips.map(\.id), ["INBOX"])
        XCTAssertEqual(c.selectedTarget, .thread("t1"), "removing a label you are not viewing keeps the thread open")
        XCTAssertEqual(c.statusMessage, "Removed Mercury")
    }

    func testRemovingTheInboxChipIsArchive() async throws {
        let s = try await seeded()
        let c = MailboxCoordinator(store: s)
        await c.start()
        await c.select(.thread("t1"))

        await c.removeLabel(.thread("t1"), labelID: "INBOX")

        let labels = try await s.labelIDs(inThread: "t1")
        XCTAssertFalse(labels.contains("INBOX"))
        XCTAssertNil(c.selectedTarget, "same as Archive: the open thread leaves the Inbox and the pane clears")
        XCTAssertEqual(c.statusMessage, "Archived")
    }

    func testRemovingTheLabelYouAreViewingClearsThePane() async throws {
        let s = try await seeded()
        let c = MailboxCoordinator(store: s)
        await c.start()
        await c.select(item: .userLabel(UserLabel(account: Account.migratedID, labelID: "L1", name: "Mercury")))
        await c.select(.thread("t1"))

        await c.removeLabel(.thread("t1"), labelID: "L1")

        XCTAssertNil(c.selectedTarget)
        XCTAssertTrue(c.reading.messages.isEmpty)
    }

    func testASyncRefreshesStarsInTheOpenConversation() async throws {
        let s = try await seeded()
        let c = MailboxCoordinator(store: s)
        await c.start()
        await c.select(.thread("t1"))
        XCTAssertEqual(c.reading.messages.first?.isStarred, false)

        // A star changed outside the app (Gmail web) reaches the store through the sync delta.
        try await s.toggleLabel(messageID: "m1", labelID: "STARRED")
        await c.syncNow(reconcilingLabels: false)

        XCTAssertEqual(c.reading.messages.first?.isStarred, true)
    }

    /// The pane keeps showing the previous conversation until a newer selection's load commits, so a
    /// chip × pressed in that window belongs to what is on screen. Fails if the chip action reads
    /// `selectedTarget`: "Inbox ×" on A would archive B and leave A in the Inbox.
    ///
    /// The window is held at the pane's own commit point. It used to be held inside the body fetch,
    /// when the pane loaded only after every body had arrived; since 2026-09-29 the pane loads first
    /// and the fetch follows (`ReadingPaneLoadingStateTests`), so the window is the load itself.
    func testAChipRemovedWhileANewerSelectionLoadsActsOnTheDisplayedConversation() async throws {
        let s = try await seeded()
        try await s.upsertThreads([Thread(id: "t2")])
        try await s.upsertMessages([Message(id: "m2", threadId: "t2", sender: "b@example.com", subject: "S2",
                                            internalDate: Date(timeIntervalSince1970: 2))])
        try await s.upsertMessageLabels([MessageLabel(messageId: "m2", labelId: "INBOX")])
        let c = MailboxCoordinator(store: s, bodyFetch: TriageTests.HookBodyFetch())
        await c.start()
        await c.select(.thread("t1"))
        XCTAssertEqual(c.reading.target, .thread("t1"))

        let gate = CommitGate()
        c.reading.beforeCommit = { point in if point == .load { await gate.holdIfArmed() } }
        c.selectFromList(.thread("t2"))
        let loading = Task { await c.loadOpened(.thread("t2")) }
        await waitUntilHeld(gate)
        XCTAssertEqual(c.reading.target, .thread("t1"), "t1 is still on screen while t2's load has not committed")

        await c.removeLabelFromOpenConversation(labelID: "INBOX")

        let displayed = try await s.labelIDs(inThread: "t1")
        let selected = try await s.labelIDs(inThread: "t2")
        XCTAssertFalse(displayed.contains("INBOX"), "the conversation on screen is the one archived")
        XCTAssertTrue(selected.contains("INBOX"), "the thread still loading must not be archived")
        gate.release()
        await loading.value
    }
}
