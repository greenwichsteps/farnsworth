import XCTest
@testable import FarnsworthUI
import MailStore

/// GRE-478: a conversation opens scrolled to its newest message.
///
/// The anchor has to fire when a load COMMITS a new conversation, and at no other time. That is the
/// whole difficulty: keying it on the message array changing would re-scroll whenever a message is
/// removed, so throwing a draft away (GRE-476) would yank the pane to the bottom, and a star refresh
/// or a chip reload would do the same.
@MainActor
final class ScrollToNewestTests: XCTestCase {
    private func store() async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertLabels([Label(id: "DRAFT", name: "Drafts", type: "system"),
                                  Label(id: "TRASH", name: "Trash", type: "system")])
        try await s.upsertThreads([Thread(id: "T"), Thread(id: "T2")])
        try await s.upsertMessages([
            Message(id: "m1", threadId: "T", sender: "a@x.com", subject: "S",
                    internalDate: Date(timeIntervalSince1970: 1)),
            Message(id: "m2", threadId: "T", sender: "b@x.com", subject: "S",
                    internalDate: Date(timeIntervalSince1970: 2)),
            Message(id: "n1", threadId: "T2", sender: "c@x.com", subject: "S2",
                    internalDate: Date(timeIntervalSince1970: 3)),
        ])
        return s
    }

    func testACommittedLoadAdvancesTheAnchor() async throws {
        let model = ReadingPaneModel(store: try await store())
        XCTAssertEqual(model.committedLoads, 0)
        await model.load(.thread("T"), accounts: [Account.migratedID])
        XCTAssertEqual(model.committedLoads, 1)
        await model.load(.thread("T2"), accounts: [Account.migratedID])
        XCTAssertEqual(model.committedLoads, 2, "a different conversation scrolls again")
    }

    /// Removing a message is NOT a new conversation. Throwing a draft away must leave the reader where
    /// they were rather than yanking the pane to the bottom.
    func testRemovingAMessageDoesNotAdvanceTheAnchor() async throws {
        let model = ReadingPaneModel(store: try await store())
        await model.load(.thread("T"), accounts: [Account.migratedID])
        let before = model.committedLoads
        model.removeMessage("m2")
        XCTAssertEqual(model.committedLoads, before)
    }

    /// Neither is a star or chip refresh, which runs after every triage action and after each sync.
    func testAStateRefreshDoesNotAdvanceTheAnchor() async throws {
        let model = ReadingPaneModel(store: try await store())
        await model.load(.thread("T"), accounts: [Account.migratedID])
        let before = model.committedLoads
        await model.reloadThreadState()
        XCTAssertEqual(model.committedLoads, before)
    }

    /// A load that loses to a newer one never commits, so it must never scroll either: the pane is
    /// showing the WINNER's conversation, and anchoring to the loser's newest message would scroll to a
    /// message that is not on screen.
    func testADroppedLoadDoesNotAdvanceTheAnchor() async throws {
        let model = ReadingPaneModel(store: try await store())
        let gate = CommitGate()
        model.beforeCommit = { @MainActor point in if point == .load { await gate.holdIfArmed() } }

        let held = Task { await model.load(.thread("T"), accounts: [Account.migratedID]) }
        await waitUntilHeld(gate)
        await model.load(.thread("T2"), accounts: [Account.migratedID])     // a newer load wins
        gate.release()
        await held.value

        XCTAssertEqual(model.committedLoads, 1, "only the winner counts")
        XCTAssertEqual(model.target, .thread("T2"))
    }

    /// What the view anchors on: the last row the conversation draws.
    func testTheAnchorIsTheLastItemDrawn() async throws {
        let model = ReadingPaneModel(store: try await store())
        await model.load(.thread("T"), accounts: [Account.migratedID])
        XCTAssertEqual(model.newestItemID, model.layoutItems.last?.id)
        XCTAssertEqual(model.newestItemID, "m2", "the newest message, which is what you came to read")
    }

    func testAnEmptyPaneHasNothingToAnchorTo() {
        let model = ReadingPaneModel(store: try! MailStore())
        XCTAssertNil(model.newestItemID)
    }
}
