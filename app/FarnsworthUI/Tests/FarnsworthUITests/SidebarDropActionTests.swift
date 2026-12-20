import XCTest
@testable import FarnsworthUI
import MailStore

/// Dropping rows onto the sidebar's Trash, All Mail and Inbox (review 2-actions-undo #2 and #3).
@MainActor
final class SidebarDropActionTests: XCTestCase {
    /// Three Inbox conversations, one message each.
    private func inboxStore() async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertLabels([Label(id: "INBOX", name: "INBOX", type: "system"),
                                  Label(id: "TRASH", name: "TRASH", type: "system"),
                                  Label(id: "SPAM", name: "SPAM", type: "system")])
        for i in 1...3 {
            try await s.upsertThreads([Thread(id: "t\(i)")])
            try await s.upsertMessages([Message(id: "m\(i)", threadId: "t\(i)", sender: "a@b.com", subject: "S\(i)",
                                                internalDate: Date(timeIntervalSince1970: Double(i)))])
            try await s.upsertMessageLabels([MessageLabel(messageId: "m\(i)", labelId: "INBOX")])
        }
        return s
    }

    private func labels(_ s: MailStore, _ id: String) async throws -> Set<String> {
        try await s.labelIDs(forMessage: id, accountId: Account.migratedID)
    }

    /// #2. One drop is one action: Undo puts back every row dropped, not only the last.
    func testUndoAfterDroppingSeveralOnTrashPutsThemAllBack() async throws {
        let s = try await inboxStore()
        let c = MailboxCoordinator(store: s)
        await c.start()

        await c.applyDroppedTargets([.thread("t1"), .thread("t2"), .thread("t3")],
                                    onto: .systemLabel(id: "TRASH", name: "Trash"))
        await c.undo()

        for i in 1...3 {
            let now = try await labels(s, "m\(i)")
            XCTAssertEqual(now, ["INBOX"], "m\(i) stayed in Trash after Undo")
        }
    }

    func testUndoAfterDroppingSeveralOnAllMailPutsThemAllBack() async throws {
        let s = try await inboxStore()
        let c = MailboxCoordinator(store: s)
        await c.start()

        await c.applyDroppedTargets([.thread("t1"), .thread("t2"), .thread("t3")], onto: .allMail)
        await c.undo()

        for i in 1...3 {
            let now = try await labels(s, "m\(i)")
            XCTAssertEqual(now, ["INBOX"], "m\(i) stayed archived after Undo")
        }
    }

    /// #3. A trashed or spam conversation dropped onto the Inbox has to leave Trash or Spam, as Move to
    /// Inbox does. Adding INBOX alone left it where it was while the status line said "Labeled Inbox".
    func testDroppingTrashAndSpamOntoTheInboxMovesThemThere() async throws {
        let s = try await inboxStore()
        try await s.removeLabel("INBOX", fromMessage: "m1", accountId: Account.migratedID)
        try await s.addLabel("TRASH", toMessage: "m1", accountId: Account.migratedID)
        try await s.removeLabel("INBOX", fromMessage: "m2", accountId: Account.migratedID)
        try await s.addLabel("SPAM", toMessage: "m2", accountId: Account.migratedID)
        for m in try await s.pendingMutations(accountId: Account.migratedID) { try await s.deleteMutation(id: m.id) }
        let c = MailboxCoordinator(store: s)
        await c.start()

        await c.applyDroppedTargets([.thread("t1"), .thread("t2")], onto: .systemLabel(id: "INBOX", name: "Inbox"))

        let trashed = try await labels(s, "m1")
        let spam = try await labels(s, "m2")
        XCTAssertEqual(trashed, ["INBOX"], "the trashed conversation stayed in Trash")
        XCTAssertEqual(spam, ["INBOX"], "the spam conversation stayed in Spam")
        XCTAssertEqual(c.statusMessage, "Moved 2 conversations to Inbox")
    }
}
