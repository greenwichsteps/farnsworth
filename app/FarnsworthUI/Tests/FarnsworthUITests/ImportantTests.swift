import XCTest
@testable import FarnsworthUI
import MailStore

/// Mark as Important / Not Important from the list's right-click menu (GRE-524; the one item, taken from another Mac mail app,
/// of the four the founder chose to build, 2026-09-28). Gmail's IMPORTANT label, so it lives in Gmail's
/// data model (A-001) and its Important mailbox is the one the sidebar already lists.
@MainActor
final class ImportantTests: XCTestCase {
    actor FakeFlush: MutationFlushing { func flush() async -> FlushOutcome { FlushOutcome() } }

    /// t1: two messages, m1a already IMPORTANT and m1b not. t2: one message, not important.
    private func store() async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertLabels([Label(id: "INBOX", name: "INBOX", type: "system"),
                                  Label(id: "IMPORTANT", name: "IMPORTANT", type: "system")])
        try await s.upsertThreads([Thread(id: "t1"), Thread(id: "t2")])
        try await s.upsertMessages([
            Message(id: "m1a", threadId: "t1", sender: "a@b.com", subject: "S", internalDate: Date(timeIntervalSince1970: 1)),
            Message(id: "m1b", threadId: "t1", sender: "a@b.com", subject: "S", internalDate: Date(timeIntervalSince1970: 2)),
            Message(id: "m2", threadId: "t2", sender: "a@b.com", subject: "S", internalDate: Date(timeIntervalSince1970: 3)),
        ])
        try await s.upsertMessageLabels([MessageLabel(messageId: "m1a", labelId: "INBOX"),
                                         MessageLabel(messageId: "m1a", labelId: "IMPORTANT"),
                                         MessageLabel(messageId: "m1b", labelId: "INBOX"),
                                         MessageLabel(messageId: "m2", labelId: "INBOX")])
        return s
    }

    private func row(_ c: MailboxCoordinator, _ id: String) -> MailRow? { c.list.rowsByID[.thread(id)] }

    func testARowKnowsWhetherItIsImportant() async throws {
        let c = MailboxCoordinator(store: try await store(), flush: FakeFlush())
        await c.start()
        XCTAssertEqual(row(c, "t1")?.isImportant, true, "any important message makes the conversation important")
        XCTAssertEqual(row(c, "t2")?.isImportant, false)
    }

    /// The caption is the action, decided once from the rows (the `SpamAction` rule): Mark as Important
    /// while any row is not, Not Important when every row is, and Mark with nothing to describe.
    func testTheCaptionFollowsTheRows() async throws {
        let c = MailboxCoordinator(store: try await store(), flush: FakeFlush())
        await c.start()
        func action(_ ids: [String]) -> ImportantAction {
            MailboxActionAvailability(target: nil, rows: ids.compactMap { row(c, $0) }, selectionCount: ids.count,
                                      newestMessageID: nil).importantAction
        }
        XCTAssertEqual(action(["t1", "t2"]), .mark)
        XCTAssertEqual(action(["t1"]), .unmark)
        XCTAssertEqual(action([]), .mark)
        XCTAssertEqual(ImportantAction.mark.label.title, "Mark as Important")
        XCTAssertEqual(ImportantAction.unmark.label.title, "Mark as Not Important")
    }

    /// Every message of the conversation, as Gmail's conversation action does, and ⌘Z reverses exactly
    /// what changed: m1a was important before, so it stays important after the undo.
    func testMarkingWritesEveryMessageAndUndoReversesOnlyWhatChanged() async throws {
        let s = try await store()
        let c = MailboxCoordinator(store: s, flush: FakeFlush())
        await c.start()

        await c.setImportant([.thread("t1"), .thread("t2")], true)

        for id in ["m1a", "m1b", "m2"] {
            let labels = try await s.labelIDs(forMessage: id, accountId: Account.migratedID)
            XCTAssertTrue(labels.contains("IMPORTANT"), "\(id) was not marked")
        }
        XCTAssertEqual(row(c, "t2")?.isImportant, true)

        await c.undo()

        let a = try await s.labelIDs(forMessage: "m1a", accountId: Account.migratedID)
        let b = try await s.labelIDs(forMessage: "m1b", accountId: Account.migratedID)
        let two = try await s.labelIDs(forMessage: "m2", accountId: Account.migratedID)
        XCTAssertTrue(a.contains("IMPORTANT"), "the undo took away importance it never added")
        XCTAssertFalse(b.contains("IMPORTANT"))
        XCTAssertFalse(two.contains("IMPORTANT"))
    }

    /// In the Important mailbox, Not Important takes the row out, and its selection with it.
    func testNotImportantInTheImportantMailboxRemovesTheRow() async throws {
        let c = MailboxCoordinator(store: try await store(), flush: FakeFlush())
        await c.start()
        await c.select(item: .systemLabel(id: "IMPORTANT", name: "Important"))
        await c.select(.thread("t1"))
        XCTAssertNotNil(row(c, "t1"), "fixture premise")

        await c.setImportant([.thread("t1")], false)

        XCTAssertNil(row(c, "t1"))
        XCTAssertTrue(c.selectedTargets.isEmpty)
    }
}
