import XCTest
@testable import MailStore

final class TrashTests: XCTestCase {
    private func store() async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertLabels([Label(id: "INBOX", name: "Inbox", type: "system"),
                                  Label(id: "TRASH", name: "Trash", type: "system")])
        try await s.upsertThreads([Thread(id: "T1")])
        try await s.upsertMessages([Message(id: "M1", threadId: "T1")])
        try await s.upsertMessageLabels([MessageLabel(messageId: "M1", labelId: "INBOX")])
        return s
    }

    func testTrashAddsTrashRemovesInboxAndEnqueues() async throws {
        let s = try await store()
        try await s.trash(messageID: "M1")
        let inTrash = try await s.messages(withLabel: "TRASH")   // bind locals: `try await` isn't allowed inside an XCTAssert autoclosure
        let inInbox = try await s.messages(withLabel: "INBOX")
        XCTAssertTrue(inTrash.contains { $0.id == "M1" })
        XCTAssertFalse(inInbox.contains { $0.id == "M1" })
        let q = try await s.pendingMutations()
        XCTAssertEqual(q.count, 1)
        XCTAssertEqual(q.first?.operation, "trash")
        XCTAssertEqual(q.first?.addLabelIDs, ["TRASH"])
        XCTAssertEqual(q.first?.removeLabelIDs, ["INBOX"])
    }

    /// GRE-523 incident, 2026-09-28: three conversations trashed from Spam, then ⌘Z, came back in the
    /// list and then vanished from Spam AND Trash, ending in All Mail with no labels. Gmail's
    /// `messages.trash` takes SPAM off (a message cannot be in both), but this store left it on and so
    /// reported taking nothing but INBOX. The undo then had nothing to restore, `messages.untrash`
    /// restored nothing either, and the next sync brought Gmail's label-less copy down.
    ///
    /// The local write must mirror Gmail's, and report SPAM as taken, so an undo carries it back: the
    /// queued untrash names SPAM in its add, which `MutationFlusher` sends as a `modify` after the untrash.
    func testTrashingSpamTakesSpamOffAndAnUndoPutsItBack() async throws {
        let s = try MailStore()
        try await s.upsertLabels([Label(id: "SPAM", name: "Spam", type: "system"),
                                  Label(id: "TRASH", name: "Trash", type: "system")])
        try await s.upsertThreads([Thread(id: "T1")])
        try await s.upsertMessages([Message(id: "M1", threadId: "T1")])
        try await s.upsertMessageLabels([MessageLabel(messageId: "M1", labelId: "SPAM")])

        let delta = try await s.trash(messageID: "M1", accountId: Account.migratedID)

        let trashed = try await s.labelIDs(forMessage: "M1", accountId: Account.migratedID)
        XCTAssertEqual(trashed, ["TRASH"], "as Gmail has it: in the Trash, no longer in Spam")
        XCTAssertEqual(delta.removed, ["SPAM"], "and the trash says it took SPAM, so an undo can return it")

        // What `MailboxCoordinator.undo` does with that delta.
        try await s.untrash(messageID: "M1", accountId: Account.migratedID, restoring: delta.removed)

        let restored = try await s.labelIDs(forMessage: "M1", accountId: Account.migratedID)
        XCTAssertEqual(restored, ["SPAM"])
        let untrash = try await s.pendingMutations().last
        XCTAssertEqual(untrash?.operation, "untrash")
        XCTAssertEqual(untrash?.addLabelIDs, ["SPAM"], "the wire must put SPAM back too, or the next sync undoes the undo")
    }

    // MARK: - GRE-527: SPAM and TRASH exclude each other, by every route
    //
    // Probed live 2026-09-28 on the founder's account, one genuine spam message: messages.trash took
    // SPAM off, modify(+SPAM) on the trashed message took TRASH off, modify(+TRASH) took SPAM off.

    private func spamTrashStore(_ label: String) async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertLabels([Label(id: "INBOX", name: "Inbox", type: "system"),
                                  Label(id: "SPAM", name: "Spam", type: "system"),
                                  Label(id: "TRASH", name: "Trash", type: "system")])
        try await s.upsertThreads([Thread(id: "T1")])
        try await s.upsertMessages([Message(id: "M1", threadId: "T1")])
        try await s.upsertMessageLabels([MessageLabel(messageId: "M1", labelId: label)])
        return s
    }

    /// Report Spam in the Trash: Gmail's result is SPAM alone, and the delta says TRASH was taken, so an
    /// undo carries it back. Before, TRASH stayed on locally and the undo restored nothing: the same
    /// strand-in-All-Mail shape as the 2026-09-28 incident, mirrored.
    func testReportingATrashedMessageAsSpamTakesTrashOffAndAnUndoPutsItBack() async throws {
        let s = try await spamTrashStore("TRASH")
        let delta = try await s.applyLabelChange(messageID: "M1", accountId: Account.migratedID,
                                                 add: ["SPAM"], remove: ["INBOX"])
        let reported = try await s.labelIDs(forMessage: "M1", accountId: Account.migratedID)
        XCTAssertEqual(reported, ["SPAM"])
        XCTAssertEqual(delta.removed, ["TRASH"])
        let queued = try await s.pendingMutations().last
        XCTAssertEqual(queued?.removeLabelIDs, ["INBOX", "TRASH"],
                       "named in the queued remove, so a permanent rejection reverts it too")

        // What `MailboxCoordinator.undo` writes for a label delta.
        try await s.applyLabelChange(messageID: "M1", accountId: Account.migratedID,
                                     add: delta.removed, remove: delta.added)
        let undone = try await s.labelIDs(forMessage: "M1", accountId: Account.migratedID)
        XCTAssertEqual(undone, ["TRASH"])
        let undoQueued = try await s.pendingMutations().last
        XCTAssertEqual(undoQueued?.addLabelIDs, ["TRASH"],
                       "the undo must put TRASH back on the wire, or the next sync strands it")
    }

    /// The other direction through the same primitive: adding TRASH takes SPAM off.
    func testAddingTrashAsALabelTakesSpamOff() async throws {
        let s = try await spamTrashStore("SPAM")
        let delta = try await s.applyLabelChange(messageID: "M1", accountId: Account.migratedID,
                                                 add: ["TRASH"], remove: [])
        let after = try await s.labelIDs(forMessage: "M1", accountId: Account.migratedID)
        XCTAssertEqual(after, ["TRASH"])
        XCTAssertEqual(delta.removed, ["SPAM"])
    }

    /// Mail that carried neither is untouched by the rule: the queued write is exactly what was asked,
    /// so a rejection's revert cannot invent a TRASH it never took.
    func testReportingOrdinaryMailQueuesExactlyWhatWasAsked() async throws {
        let s = try await spamTrashStore("INBOX")
        let delta = try await s.applyLabelChange(messageID: "M1", accountId: Account.migratedID,
                                                 add: ["SPAM"], remove: ["INBOX"])
        XCTAssertEqual(delta.removed, ["INBOX"])
        let queued = try await s.pendingMutations().last
        XCTAssertEqual(queued?.removeLabelIDs, ["INBOX"])
    }

    func testTrashThreadTrashesEveryMessage() async throws {
        let s = try await store()
        try await s.upsertMessages([Message(id: "M2", threadId: "T1")])
        try await s.upsertMessageLabels([MessageLabel(messageId: "M2", labelId: "INBOX")])
        try await s.trash(threadID: "T1")
        let inTrash = try await s.messages(withLabel: "TRASH")
        let inInbox = try await s.messages(withLabel: "INBOX")
        XCTAssertEqual(Set(inTrash.map(\.id)), ["M1", "M2"])
        XCTAssertTrue(inInbox.isEmpty)
        let q = try await s.pendingMutations()
        XCTAssertEqual(q.count, 2, "one trash mutation per message")
        XCTAssertTrue(q.allSatisfy { $0.operation == "trash" })
    }

    func testUntrashThreadRestoresEveryMessage() async throws {
        let s = try await store()
        try await s.upsertMessages([Message(id: "M2", threadId: "T1")])
        try await s.upsertMessageLabels([MessageLabel(messageId: "M2", labelId: "INBOX")])
        try await s.trash(threadID: "T1")
        try await s.untrash(threadID: "T1")
        let inInbox = try await s.messages(withLabel: "INBOX")
        let inTrash = try await s.messages(withLabel: "TRASH")
        XCTAssertEqual(Set(inInbox.map(\.id)), ["M1", "M2"])
        XCTAssertTrue(inTrash.isEmpty)
        // Not vacuous: prove the untrash op actually ran per message (else the no-op stub, which leaves
        // everything in INBOX, would pass the end-state checks above for the wrong reason).
        let q = try await s.pendingMutations()
        XCTAssertEqual(q.filter { $0.operation == "untrash" }.count, 2)
    }

    func testUntrashInverse() async throws {
        let s = try await store()
        try await s.trash(messageID: "M1")
        try await s.untrash(messageID: "M1")
        let inInbox = try await s.messages(withLabel: "INBOX")
        let inTrash = try await s.messages(withLabel: "TRASH")
        XCTAssertTrue(inInbox.contains { $0.id == "M1" })
        XCTAssertFalse(inTrash.contains { $0.id == "M1" })
        let q = try await s.pendingMutations()
        XCTAssertEqual(q.last?.operation, "untrash")
    }

    /// GRE-481: restoring a draft must not file it in the Inbox. The INBOX add on `untrash` is a local
    /// optimistic guess that is right for ordinary mail (trash removed INBOX on the way in) and wrong
    /// for a draft, which never had it. Gmail's own `messages.untrash` restores the real prior labels,
    /// so this is about what the user sees until the next sync.
    func testUntrashingADraftDoesNotPutItInTheInbox() async throws {
        let s = try MailStore()
        try await s.upsertLabels([Label(id: "DRAFT", name: "Drafts", type: "system"),
                                  Label(id: "TRASH", name: "Trash", type: "system"),
                                  Label(id: "INBOX", name: "Inbox", type: "system")])
        try await s.upsertThreads([Thread(id: "T1")])
        try await s.upsertMessages([Message(id: "M1", threadId: "T1", sender: "a@b.com", subject: "S")])
        try await s.upsertMessageLabels([MessageLabel(messageId: "M1", labelId: "DRAFT")])

        try await s.trash(messageID: "M1")
        try await s.untrash(messageID: "M1")

        let labels = try await s.labelIDs(forMessage: "M1")
        XCTAssertFalse(labels.contains("TRASH"))
        XCTAssertFalse(labels.contains("INBOX"), "a draft has no business in the Inbox")
        XCTAssertTrue(labels.contains("DRAFT"), "and it is still a draft")
    }

    /// The ordinary case must keep its INBOX restore, or trashing and untrashing normal mail silently
    /// archives it.
    func testUntrashingOrdinaryMailStillRestoresTheInbox() async throws {
        let s = try MailStore()
        try await s.upsertLabels([Label(id: "TRASH", name: "Trash", type: "system"),
                                  Label(id: "INBOX", name: "Inbox", type: "system")])
        try await s.upsertThreads([Thread(id: "T1")])
        try await s.upsertMessages([Message(id: "M1", threadId: "T1", sender: "a@b.com", subject: "S")])
        try await s.upsertMessageLabels([MessageLabel(messageId: "M1", labelId: "INBOX")])

        try await s.trash(messageID: "M1")
        try await s.untrash(messageID: "M1")

        let labels = try await s.labelIDs(forMessage: "M1")
        XCTAssertFalse(labels.contains("TRASH"))
        XCTAssertTrue(labels.contains("INBOX"))
    }
}
