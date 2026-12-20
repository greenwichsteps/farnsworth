import XCTest
@testable import MailStore

final class ApplyLabelChangeTests: XCTestCase {
    private func store() async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertLabels([Label(id: "INBOX", name: "Inbox", type: "system"),
                                  Label(id: "STARRED", name: "Starred", type: "system"),
                                  Label(id: "UNREAD", name: "Unread", type: "system")])
        try await s.upsertThreads([Thread(id: "T1")])
        try await s.upsertMessages([Message(id: "M1", threadId: "T1")])
        try await s.upsertMessageLabels([MessageLabel(messageId: "M1", labelId: "INBOX"),
                                         MessageLabel(messageId: "M1", labelId: "UNREAD")])
        return s
    }

    func testArchiveRemovesInboxAndEnqueues() async throws {
        let s = try await store()
        try await s.archive(messageID: "M1")
        let inbox = try await s.messages(withLabel: "INBOX")
        XCTAssertFalse(inbox.contains { $0.id == "M1" })
        let q = try await s.pendingMutations()
        XCTAssertEqual(q.count, 1)
        XCTAssertEqual(q.first?.removeLabelIDs, ["INBOX"])
    }

    func testStarAndRead() async throws {
        let s = try await store()
        try await s.setStarred(messageID: "M1", true)
        try await s.setRead(messageID: "M1", true)
        let starred = try await s.messages(withLabel: "STARRED")
        XCTAssertTrue(starred.contains { $0.id == "M1" })
        let unread = try await s.messages(withLabel: "UNREAD")
        XCTAssertFalse(unread.contains { $0.id == "M1" })
        let count = try await s.pendingMutations().count
        XCTAssertEqual(count, 2)
    }

    func testRevertUndoesLocally() async throws {
        let s = try await store()
        try await s.applyLabelChange(messageID: "M1", add: ["STARRED"], remove: ["INBOX"])
        try await s.revertLabelChange(messageID: "M1", add: ["STARRED"], remove: ["INBOX"])
        let inbox = try await s.messages(withLabel: "INBOX")
        XCTAssertTrue(inbox.contains { $0.id == "M1" })
        let starred = try await s.messages(withLabel: "STARRED")
        XCTAssertFalse(starred.contains { $0.id == "M1" })
    }

    // MARK: - GRE-434: dragging a thread onto Starred

    private func twoMessageThread() async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertLabels([Label(id: "STARRED", name: "Starred", type: "system"),
                                  Label(id: "INBOX", name: "Inbox", type: "system")])
        try await s.upsertThreads([Thread(id: "T1")])
        try await s.upsertMessages([
            Message(id: "M1", threadId: "T1", internalDate: Date(timeIntervalSince1970: 1)),
            Message(id: "M2", threadId: "T1", internalDate: Date(timeIntervalSince1970: 2)),
        ])
        return s
    }

    /// Gmail's thread star is a UNION (verified live in GRE-427): one starred message makes the whole
    /// thread starred, and Gmail itself writes exactly one label. The general per-message write used for
    /// user labels put STARRED on every message, so a drag fired N `messages.modify` calls and the
    /// conversation then showed N filled stars where the row star shows one.
    func testStarringAThreadWritesExactlyOneLabel() async throws {
        let s = try await twoMessageThread()

        let starredMessage = try await s.starThread("T1")

        XCTAssertEqual(starredMessage, "M2", "and it reports WHICH message, so the drop is undoable")
        let starred = try await s.messageIDs(inThread: "T1", withLabel: "STARRED")
        XCTAssertEqual(starred, ["M2"], "the newest message only")
        let queued = try await s.pendingMutations()
        XCTAssertEqual(queued.map(\.messageId), ["M2"], "and exactly one call reaches Gmail")
    }

    /// Idempotence is what makes this safe for a drag: dropping an already-starred thread onto Starred
    /// must not add a second label, and must not queue a second call.
    func testStarringAnAlreadyStarredThreadDoesNothing() async throws {
        let s = try await twoMessageThread()
        try await s.applyLabelChange(messageID: "M1", add: ["STARRED"], remove: [])
        let before = try await s.pendingMutations().count

        let starredMessage = try await s.starThread("T1")

        XCTAssertNil(starredMessage)
        let starred = try await s.messageIDs(inThread: "T1", withLabel: "STARRED")
        XCTAssertEqual(starred, ["M1"], "the existing star is left exactly where it was")
        let after = try await s.pendingMutations().count
        XCTAssertEqual(after, before, "and nothing new is queued")
    }

    /// The thread must still READ as starred afterwards, which is the whole point of the union.
    func testAThreadStarredOnItsNewestMessageIsStarred() async throws {
        let s = try await twoMessageThread()
        try await s.starThread("T1")
        let summaries = try await s.threadSummaries(inLabel: "STARRED", accounts: [Account.migratedID])
        XCTAssertEqual(summaries.map(\.id), ["T1"])
    }

    /// The revert half of GRE-485's C1, pinned separately from the flusher's `try?` because the two
    /// fixes overlap and either alone would keep the queue moving.
    ///
    /// `message_label.labelId` is a NOT NULL FK, so putting a label back on a message after that
    /// label has been deleted throws SQLite 19. Skipping is also right on the merits: the label is
    /// gone from Gmail, so there is nothing to restore the message to.
    func testRevertingDoesNotResurrectALabelThatHasBeenDeleted() async throws {
        let s = try MailStore()
        try await s.upsertLabels([Label(id: "INBOX", name: "Inbox", type: "system"),
                                  Label(id: "Label_9", name: "Work", type: "user")])
        try await s.upsertThreads([Thread(id: "T1")])
        try await s.upsertMessages([Message(id: "M1", threadId: "T1")])
        try await s.upsertMessageLabels([MessageLabel(messageId: "M1", labelId: "Label_9")])
        try await s.deleteLabel(id: "Label_9", accountId: Account.migratedID)          // as `reconcileLabels` would

        try await s.revertLabelChange(messageID: "M1", add: [], remove: ["Label_9"])

        let labels = try await s.labelIDs(forMessage: "M1")
        XCTAssertFalse(labels.contains("Label_9"))
    }
}
