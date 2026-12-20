import XCTest
@testable import FarnsworthUI
import MailStore

/// A bulk Move to Trash, Move Back or Star whose store write fails part way (a row removed by a sync
/// between the list render and the action) must still arm Undo for what landed and say so, as
/// `mutate(pairs:)` does (review 2-actions-undo #4). Before, the throw dropped what had landed: no Undo,
/// no status, and ⌘Z then reversed an older, unrelated action.
@MainActor
final class BulkPartialFailureTests: XCTestCase {
    private let a = Account.migratedID
    private let partialLine = "Couldn't save all of that. Press ⌘Z to undo the rest."

    private func store() async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertLabels([Label(id: "INBOX", name: "INBOX", type: "system"),
                                  Label(id: "TRASH", name: "TRASH", type: "system"),
                                  Label(id: "STARRED", name: "STARRED", type: "system")])
        try await s.upsertThreads([Thread(id: "t1")])
        try await s.upsertMessages([Message(id: "m1", threadId: "t1", sender: "a@b.com", subject: "S",
                                            internalDate: Date(timeIntervalSince1970: 1))])
        try await s.upsertMessageLabels([MessageLabel(messageId: "m1", labelId: "INBOX")])
        return s
    }

    private func m(_ id: String) -> MailTarget { .message(account: a, id: id) }

    func testAPartlyFailedTrashUndoesWhatLanded() async throws {
        let s = try await store()
        let c = MailboxCoordinator(store: s)
        await c.start()

        _ = await c.trash([m("m1"), m("gone")])

        XCTAssertEqual(c.statusMessage, partialLine)
        await c.undo()
        let labels = try await s.labelIDs(forMessage: "m1", accountId: a)
        XCTAssertEqual(labels, ["INBOX"], "Undo did not put back the message that was trashed")
    }

    func testAPartlyFailedMoveBackUndoesWhatLanded() async throws {
        let s = try await store()
        try await s.trash(messageID: "m1", accountId: a)
        let c = MailboxCoordinator(store: s)
        await c.start()

        await c.untrash([m("m1"), m("gone")])

        XCTAssertEqual(c.statusMessage, partialLine)
        await c.undo()
        let labels = try await s.labelIDs(forMessage: "m1", accountId: a)
        XCTAssertTrue(labels.contains("TRASH"), "Undo did not re-trash the message that was moved back")
    }

    func testAPartlyFailedStarUndoesWhatLanded() async throws {
        let s = try await store()
        let c = MailboxCoordinator(store: s)
        await c.start()

        await c.setStarred([m("m1"), m("gone")], true)

        XCTAssertEqual(c.statusMessage, partialLine)
        await c.undo()
        let labels = try await s.labelIDs(forMessage: "m1", accountId: a)
        XCTAssertFalse(labels.contains("STARRED"), "Undo did not unstar the message that was starred")
    }
}
