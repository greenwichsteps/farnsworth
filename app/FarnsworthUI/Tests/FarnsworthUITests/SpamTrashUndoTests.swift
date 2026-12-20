import XCTest
@testable import FarnsworthUI
import MailStore

/// The founder's sequence on 2026-09-28, end to end: in Spam, three conversations selected, Trash
/// from the right-click menu, then ⌘Z. The rows came back, then vanished again on the next sync and
/// were in neither Spam nor Trash. The store's trash kept SPAM that Gmail's removes, so the undo
/// restored nothing on the wire (see `TrashTests.testTrashingSpamTakesSpamOffAndAnUndoPutsItBack`).
///
/// A queued mutation is what reaches Gmail, so that is what this asserts: after the undo, every
/// untrash names SPAM in its add. The list assertion alone would pass on the defect, because the
/// defect kept SPAM locally.
@MainActor
final class SpamTrashUndoTests: XCTestCase {
    actor FakeFlush: MutationFlushing { func flush() async -> FlushOutcome { FlushOutcome() } }

    func testTrashingSpamThenUndoingPutsSpamBackOnTheWire() async throws {
        let s = try MailStore()
        try await s.upsertLabels([Label(id: "INBOX", name: "INBOX", type: "system"),
                                  Label(id: "SPAM", name: "SPAM", type: "system"),
                                  Label(id: "TRASH", name: "TRASH", type: "system")])
        for i in 1...3 {
            try await s.upsertThreads([Thread(id: "t\(i)")])
            try await s.upsertMessages([Message(id: "m\(i)", threadId: "t\(i)", sender: "a@b.com", subject: "S",
                                                internalDate: Date(timeIntervalSince1970: TimeInterval(i)))])
            try await s.upsertMessageLabels([MessageLabel(messageId: "m\(i)", labelId: "SPAM")])
        }
        let c = MailboxCoordinator(store: s, flush: FakeFlush())
        await c.start()
        await c.select(item: .systemLabel(id: "SPAM", name: "Spam"))
        c.selectFromList([.thread("t1"), .thread("t2"), .thread("t3")])

        // What the list menu's Trash item runs over a right-click inside the selection.
        await c.perform(TrashAction.trash, on: c.ordered(c.selectedTargets))
        XCTAssertTrue(c.list.rows.isEmpty, "trashed out of Spam")

        await c.undo()

        let untrashes = try await s.pendingMutations().filter { $0.operation == "untrash" }
        XCTAssertEqual(Set(untrashes.map(\.messageId)), ["m1", "m2", "m3"])
        XCTAssertTrue(untrashes.allSatisfy { $0.addLabelIDs == ["SPAM"] },
                      "each undo must put SPAM back on Gmail, or the next sync strands the mail in All Mail")
        XCTAssertEqual(Set(c.list.rows.map(\.id)), [.thread("t1"), .thread("t2"), .thread("t3")])
    }

    /// GRE-527, the mirror: in Trash, Report Spam, then ⌘Z. Gmail's modify(+SPAM) takes TRASH off
    /// (probed live 2026-09-28), so the undo must write TRASH back on the wire, or the next sync
    /// strands the mail in All Mail with no labels, exactly as the trash-from-Spam case did.
    func testReportingTrashedMailAsSpamThenUndoingPutsTrashBackOnTheWire() async throws {
        let s = try MailStore()
        try await s.upsertLabels([Label(id: "INBOX", name: "INBOX", type: "system"),
                                  Label(id: "SPAM", name: "SPAM", type: "system"),
                                  Label(id: "TRASH", name: "TRASH", type: "system")])
        for i in 1...2 {
            try await s.upsertThreads([Thread(id: "t\(i)")])
            try await s.upsertMessages([Message(id: "m\(i)", threadId: "t\(i)", sender: "a@b.com", subject: "S",
                                                internalDate: Date(timeIntervalSince1970: TimeInterval(i)))])
            try await s.upsertMessageLabels([MessageLabel(messageId: "m\(i)", labelId: "TRASH")])
        }
        let c = MailboxCoordinator(store: s, flush: FakeFlush())
        await c.start()
        await c.select(item: .systemLabel(id: "TRASH", name: "Trash"))
        c.selectFromList([.thread("t1"), .thread("t2")])

        await c.perform(SpamAction.report, on: c.ordered(c.selectedTargets))
        XCTAssertTrue(c.list.rows.isEmpty, "reported out of the Trash")
        let reported = try await s.labelIDs(forMessage: "m1", accountId: Account.migratedID)
        XCTAssertEqual(reported, ["SPAM"], "as Gmail has it: in Spam, no longer in the Trash")

        await c.undo()

        let undos = try await s.pendingMutations().filter { $0.removeLabelIDs.contains("SPAM") }
        XCTAssertEqual(Set(undos.map(\.messageId)), ["m1", "m2"])
        XCTAssertTrue(undos.allSatisfy { $0.addLabelIDs == ["TRASH"] },
                      "each undo must put TRASH back on Gmail: \(undos.map(\.addLabelIDs))")
        XCTAssertEqual(Set(c.list.rows.map(\.id)), [.thread("t1"), .thread("t2")])
    }
}
