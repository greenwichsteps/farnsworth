import XCTest
@testable import FarnsworthUI
import MailStore

/// Undo a triage action (GRE-414). The founder's ask, 2026-09-22: "undo any movement, send trash,
/// archive, etc."
///
/// Every case asserts the STORE's labels after the undo, not merely that a mutation was queued: the
/// point is that the mail ends up where it started.
@MainActor
final class TriageUndoTests: XCTestCase {
    actor FakeFlush: MutationFlushing { func flush() async -> FlushOutcome { FlushOutcome() } }

    private func store() async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertLabels(["INBOX", "UNREAD", "TRASH", "SPAM", "WORK", "DRAFT"]
            .map { Label(id: $0, name: $0, type: $0 == "WORK" ? "user" : "system") })
        try await s.upsertThreads([Thread(id: "t1")])
        try await s.upsertMessages([Message(id: "m1", threadId: "t1", sender: "a@b.com",
                                            subject: "S", internalDate: Date(timeIntervalSince1970: 1))])
        try await s.upsertMessageLabels([MessageLabel(messageId: "m1", labelId: "INBOX")])
        return s
    }

    private func coordinator(_ s: MailStore) async -> MailboxCoordinator {
        let c = MailboxCoordinator(store: s, flush: FakeFlush())
        await c.start()
        return c
    }

    private func labels(_ s: MailStore) async throws -> Set<String> {
        try await s.labelIDs(forMessage: "m1")
    }

    func testUndoingAnArchivePutsItBackInTheInbox() async throws {
        let s = try await store(); let c = await coordinator(s)
        await c.archive(.thread("t1"))
        var now = try await labels(s)
        XCTAssertFalse(now.contains("INBOX"))

        await c.undo()

        now = try await labels(s)
        XCTAssertTrue(now.contains("INBOX"), "undo did not restore the Inbox")
    }

    func testUndoingATrashRestoresTheMessage() async throws {
        let s = try await store(); let c = await coordinator(s)
        await c.trash(.thread("t1"))
        let trashed = try await labels(s)
        XCTAssertTrue(trashed.contains("TRASH"))

        await c.undo()

        let restored = try await labels(s)
        XCTAssertFalse(restored.contains("TRASH"), "undo left it in the Trash")
        XCTAssertTrue(restored.contains("INBOX"), "it came out of the Trash but not back into the Inbox")
    }

    /// A move is the case with two halves: the destination goes on and the source comes off, so undo
    /// has to do both. This is why the inverse is captured as a delta rather than recomputed.
    func testUndoingAMoveRemovesTheDestinationAndRestoresTheSource() async throws {
        let s = try await store(); let c = await coordinator(s)
        await c.select(item: .systemLabel(id: "INBOX", name: "Inbox"))
        await c.moveTo(.thread("t1"), label: .primary("WORK"))
        var now = try await labels(s)
        XCTAssertTrue(now.contains("WORK")); XCTAssertFalse(now.contains("INBOX"))

        await c.undo()

        now = try await labels(s)
        XCTAssertFalse(now.contains("WORK"), "the destination label survived the undo")
        XCTAssertTrue(now.contains("INBOX"), "the source mailbox was not restored")
    }

    func testUndoingAReportSpamTakesItOutOfSpam() async throws {
        let s = try await store(); let c = await coordinator(s)
        await c.moveToSpam(.thread("t1"))
        let spammed = try await labels(s)
        XCTAssertTrue(spammed.contains("SPAM"))

        await c.undo()

        let now = try await labels(s)
        XCTAssertFalse(now.contains("SPAM"))
        XCTAssertTrue(now.contains("INBOX"))
    }

    /// No redo in this pass, so the record disarms itself.
    ///
    /// Asserted on `pendingUndo` rather than on the mail, because every inverse here happens to be
    /// IDEMPOTENT: running "add INBOX, remove WORK" twice lands in the same place, so a
    /// labels-after-two-undos assertion passes whether or not the record is cleared. That version of
    /// this test proved nothing, which a mutation showed.
    func testUndoDisarmsItself() async throws {
        let s = try await store(); let c = await coordinator(s)
        await c.archive(.thread("t1"))
        XCTAssertNotNil(c.pendingUndo)

        await c.undo()

        XCTAssertNil(c.pendingUndo, "undo stayed armed, so Edit > Undo would still offer it")
    }

    /// A non-reversible action in between must not displace the undo the user is still expecting.
    /// The record is assigned, never cleared, for exactly this.
    ///
    /// Mark-read-on-open is the probe, and it is the right one because it can never BECOME
    /// reversible: it is not something the user did, so there is nothing for ⌘Z to mean. Three
    /// earlier probes rotted. `select` was first and never actually ran, because archiving had taken
    /// the row out of the list; then `toggleRead`, which became reversible an hour later; then
    /// `recategorize`, which became reversible the moment an undo carried a per-message delta. The
    /// UNREAD assertion below is what stops the "never ran" version happening again.
    func testANonReversibleActionDoesNotDisplaceTheUndo() async throws {
        let s = try await store()
        try await s.upsertThreads([Thread(id: "t2")])
        try await s.upsertMessages([Message(id: "m2", threadId: "t2", sender: "c@d.com", subject: "S",
                                            internalDate: Date(timeIntervalSince1970: 2))])
        try await s.upsertMessageLabels([MessageLabel(messageId: "m2", labelId: "INBOX"),
                                         MessageLabel(messageId: "m2", labelId: "UNREAD")])
        let c = await coordinator(s)
        await c.select(item: .systemLabel(id: "INBOX", name: "Inbox"))

        await c.archive(.thread("t1"))
        await c.select(.thread("t2"))   // unread, so mark-read-on-open really fires

        let opened = try await s.labelIDs(forMessage: "m2")
        XCTAssertFalse(opened.contains("UNREAD"), "the probe never ran, so the rest proves nothing")
        XCTAssertNotNil(c.pendingUndo, "an implicit action threw away the pending undo")
        XCTAssertEqual(c.pendingUndo?.name, "Archive")

        await c.undo()

        let kept = try await labels(s)
        XCTAssertTrue(kept.contains("INBOX"))
    }

    func testThereIsNothingToUndoAtRest() async throws {
        let s = try await store(); let c = await coordinator(s)
        XCTAssertNil(c.pendingUndo)
        await c.undo()   // must not crash or change anything
        let unchanged = try await labels(s)
        XCTAssertTrue(unchanged.contains("INBOX"))
    }

    // MARK: the founder's report, 2026-09-22

    /// Undoing a thread action must not touch messages the action never changed.
    ///
    /// The founder archived a thread holding trashed drafts, pressed ⌘Z, and the drafts came back
    /// into the Inbox with it. `applyLabelChange(threadID:)` removes INBOX from every message, so the
    /// naive inverse ADDED it to every message, drafts that never had it included. The store now
    /// reports what it actually changed and the undo is scoped to that.
    func testUndoingAnArchiveLeavesTrashedDraftsAlone() async throws {
        let s = try await store()
        try await s.upsertMessages([Message(id: "d1", threadId: "t1", sender: "me@x.com",
                                            subject: "S", internalDate: Date(timeIntervalSince1970: 2))])
        try await s.upsertMessageLabels([MessageLabel(messageId: "d1", labelId: "DRAFT"),
                                         MessageLabel(messageId: "d1", labelId: "TRASH")])
        let c = await coordinator(s)

        await c.archive(.thread("t1"))
        await c.undo()

        let draft = try await s.labelIDs(forMessage: "d1")
        XCTAssertFalse(draft.contains("INBOX"), "a trashed draft was pulled into the Inbox by the undo")
        XCTAssertTrue(draft.contains("TRASH"), "the trashed draft did not stay trashed")
        let original = try await s.labelIDs(forMessage: "m1")
        XCTAssertTrue(original.contains("INBOX"), "the message that WAS archived did not come back")
    }

    /// The same shape for trash: undoing a thread trash must restore only what that trash trashed,
    /// leaving a draft that was already in the Trash where it was.
    func testUndoingATrashLeavesAlreadyTrashedDraftsAlone() async throws {
        let s = try await store()
        try await s.upsertMessages([Message(id: "d1", threadId: "t1", sender: "me@x.com",
                                            subject: "S", internalDate: Date(timeIntervalSince1970: 2))])
        try await s.upsertMessageLabels([MessageLabel(messageId: "d1", labelId: "DRAFT"),
                                         MessageLabel(messageId: "d1", labelId: "TRASH")])
        let c = await coordinator(s)

        await c.trash(.thread("t1"))
        await c.undo()

        let draft = try await s.labelIDs(forMessage: "d1")
        XCTAssertTrue(draft.contains("TRASH"), "an already-trashed draft was restored by the undo")
        let original = try await s.labelIDs(forMessage: "m1")
        XCTAssertFalse(original.contains("TRASH"), "the message that WAS trashed did not come back")
    }

    /// An action that changed nothing arms no undo, or ⌘Z would appear to offer something and then
    /// silently do nothing. It must also leave the PREVIOUS undo alone, which is the half the first
    /// version of this test never checked: it bound `armed` and never compared anything to it, so
    /// deleting the guard left it green.
    func testANoOpActionArmsNoUndo() async throws {
        let s = try await store(); let c = await coordinator(s)
        await c.archive(.thread("t1"))
        let armed = c.pendingUndo
        XCTAssertEqual(armed?.name, "Archive")

        await c.archive(.thread("t1"))   // already archived, so this changes nothing

        XCTAssertEqual(c.pendingUndo, armed,
                       "a no-op armed an undo of its own, displacing the one the user was expecting")
    }

    // MARK: the rest of the actions (founder question, 2026-09-22)

    func testUndoingAnAppliedLabelRemovesIt() async throws {
        let s = try await store(); let c = await coordinator(s)
        await c.applyLabel(.thread("t1"), label: .primary("WORK"))
        let labelled = try await labels(s)
        XCTAssertTrue(labelled.contains("WORK"))

        await c.undo()

        let after = try await labels(s)
        XCTAssertFalse(after.contains("WORK"), "the label survived its undo")
        XCTAssertTrue(after.contains("INBOX"), "undoing a LABEL must not touch the mailbox")
    }

    func testUndoingARemovedLabelPutsItBack() async throws {
        let s = try await store()
        try await s.upsertMessageLabels([MessageLabel(messageId: "m1", labelId: "WORK")])
        let c = await coordinator(s)
        await c.removeLabel(.thread("t1"), labelID: "WORK")
        let gone = try await labels(s)
        XCTAssertFalse(gone.contains("WORK"))

        await c.undo()

        let back = try await labels(s)
        XCTAssertTrue(back.contains("WORK"))
    }

    /// Mark as read, then undo, and it is unread again. A toggle decides its direction inside the
    /// store's write transaction, so the coordinator learns what moved by comparing before and after.
    func testUndoingMarkAsReadMakesItUnreadAgain() async throws {
        let s = try await store()
        try await s.upsertMessageLabels([MessageLabel(messageId: "m1", labelId: "UNREAD")])
        let c = await coordinator(s)

        await c.toggleRead(.thread("t1"))          // marks read
        let read = try await labels(s)
        XCTAssertFalse(read.contains("UNREAD"))

        await c.undo()

        let unread = try await labels(s)
        XCTAssertTrue(unread.contains("UNREAD"), "undo did not restore the unread state")
    }

    func testUndoingAStarUnstarsIt() async throws {
        let s = try await store()
        try await s.upsertLabels([Label(id: "STARRED", name: "STARRED", type: "system")])
        let c = await coordinator(s)

        await c.toggleStar(.thread("t1"))
        let starred = try await labels(s)
        XCTAssertTrue(starred.contains("STARRED"))

        await c.undo()

        let plain = try await labels(s)
        XCTAssertFalse(plain.contains("STARRED"), "undo left it starred")
    }

    /// A toggle's undo must be scoped like every other: marking a THREAD read touches only the
    /// messages that were unread, so undoing must not make a long-read sibling unread.
    func testUndoingMarkAsReadDoesNotUnreadSiblingsThatWereAlreadyRead() async throws {
        let s = try await store()
        try await s.upsertMessages([Message(id: "m2", threadId: "t1", sender: "b@x.com", subject: "S",
                                            internalDate: Date(timeIntervalSince1970: 2))])
        // m1 unread, m2 read.
        try await s.upsertMessageLabels([MessageLabel(messageId: "m1", labelId: "UNREAD"),
                                         MessageLabel(messageId: "m2", labelId: "INBOX")])
        let c = await coordinator(s)

        await c.toggleRead(.thread("t1"))
        await c.undo()

        let m2 = try await s.labelIDs(forMessage: "m2")
        XCTAssertFalse(m2.contains("UNREAD"), "a message that was already read came back unread")
        let m1 = try await s.labelIDs(forMessage: "m1")
        XCTAssertTrue(m1.contains("UNREAD"), "the message that was marked read did not come back")
    }

    // MARK: founder reports, 2026-09-22 (second round)

    /// ⌘Z must be live the instant the optimistic write lands, not when Gmail answers.
    ///
    /// The undo used to be armed AFTER `applyStoreChange` returned, and that call awaits the network
    /// flush, so pressing ⌘Z quickly did nothing: "i have to wait a few seconds". A flush that never
    /// finishes is the sharpest version of the same thing, which is what this uses.
    func testTheUndoIsArmedBeforeTheFlushCompletes() async throws {
        actor Hanging: MutationFlushing {
            func flush() async -> FlushOutcome { try? await Task.sleep(for: .seconds(60)); return FlushOutcome() }
        }
        let s = try await store()
        let c = MailboxCoordinator(store: s, flush: Hanging())
        await c.start()

        let action = Task { await c.archive(.thread("t1")) }
        // Wait (up to 10 s) for the optimistic write; the flush hangs for 60 s, so an undo armed only
        // after it would still be nil here.
        for _ in 0..<1000 where c.pendingUndo == nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNotNil(c.pendingUndo, "⌘Z was dead until the network answered")
        action.cancel()
    }

    /// A thread star must land on a message the conversation will SHOW. It used to take the newest
    /// message outright, which is a trashed draft whenever one is latest, and since GRE-484 a
    /// trashed message contributes nothing to the row's labels, so the star was written and the row
    /// stayed hollow.
    func testStarringAThreadLandsOnAVisibleMessage() async throws {
        let s = try await store()
        try await s.upsertLabels([Label(id: "STARRED", name: "STARRED", type: "system")])
        try await s.upsertMessages([Message(id: "d1", threadId: "t1", sender: "me@x.com", subject: "S",
                                            internalDate: Date(timeIntervalSince1970: 9))])   // newest
        try await s.upsertMessageLabels([MessageLabel(messageId: "d1", labelId: "DRAFT"),
                                         MessageLabel(messageId: "d1", labelId: "TRASH")])
        let c = await coordinator(s)

        await c.toggleStar(.thread("t1"))

        let onDraft = try await s.labelIDs(forMessage: "d1")
        XCTAssertFalse(onDraft.contains("STARRED"), "the star landed on a trashed draft")
        let onVisible = try await s.labelIDs(forMessage: "m1")
        XCTAssertTrue(onVisible.contains("STARRED"), "nothing visible in the thread got the star")
    }

    /// Starring one message from inside the open conversation was the last star route with no undo.
    func testUndoingAMessageStarInTheOpenConversation() async throws {
        let s = try await store()
        try await s.upsertLabels([Label(id: "STARRED", name: "STARRED", type: "system")])
        let c = await coordinator(s)
        await c.reading.load(.thread("t1"), accounts: [Account.migratedID])

        await c.toggleStarInOpenConversation(messageID: "m1", accountId: Account.migratedID)
        let starred = try await labels(s)
        XCTAssertTrue(starred.contains("STARRED"))

        await c.undo()

        let plain = try await labels(s)
        XCTAssertFalse(plain.contains("STARRED"), "⌘Z did nothing after starring a message")
    }

    // MARK: whole-branch review, 2026-09-22

    /// The Critical. `moveToInbox` is `add INBOX, remove [SPAM, TRASH]`, and the inverse used to be
    /// that pair swapped, so undoing it wrote SPAM and TRASH onto a message that had carried neither.
    /// SPAM is live-verified to stick in Gmail (GRE-394), so ⌘Z after "Move to Inbox" would have filed
    /// ordinary archived mail as spam and trashed it, while the status line said "Undid move to
    /// inbox".
    ///
    /// Narrowing the undo to the messages that CHANGED does not catch this: m1 really did change. The
    /// inverse has to be narrowed to the labels each message actually carried as well.
    func testUndoingAMoveToInboxDoesNotMarkItSpamOrTrashIt() async throws {
        let s = try await store()
        try await s.applyLabelChange(messageID: "m1", add: [], remove: ["INBOX"])   // archived
        let c = await coordinator(s)

        await c.moveToInbox(.thread("t1"))
        let moved = try await labels(s)
        XCTAssertTrue(moved.contains("INBOX"))

        await c.undo()

        let after = try await labels(s)
        XCTAssertFalse(after.contains("SPAM"), "undoing a move to the Inbox marked the mail as spam")
        XCTAssertFalse(after.contains("TRASH"), "undoing a move to the Inbox trashed the mail")
        XCTAssertFalse(after.contains("INBOX"), "the move itself was not undone")
        // The local half is only half of it: the same swap was queued for Gmail, where SPAM sticks.
        let queued = try await s.pendingMutations().flatMap(\.addLabelIDs)
        XCTAssertFalse(queued.contains("SPAM"), "a messages.modify adding SPAM was queued for Gmail")
    }

    /// Undoing a trash puts the mail back where it WAS, and archived mail was not in the Inbox.
    /// `untrash` files a message there, and since 2026-09-22 that add reaches Gmail too, so ⌘Z after
    /// trashing an archived conversation moved it somewhere the user had never put it.
    func testUndoingATrashDoesNotFileArchivedMailInTheInbox() async throws {
        let s = try await store()
        try await s.applyLabelChange(messageID: "m1", add: [], remove: ["INBOX"])   // archived
        let c = await coordinator(s)

        await c.trash(.thread("t1"))
        await c.undo()

        let after = try await labels(s)
        XCTAssertFalse(after.contains("TRASH"), "the trash was not undone")
        XCTAssertFalse(after.contains("INBOX"), "undoing the trash of archived mail filed it in the Inbox")
        let restores = try await s.pendingMutations().filter { $0.operation == "untrash" }
        XCTAssertEqual(restores.flatMap(\.addLabelIDs), [], "and Gmail was told to add INBOX as well")
    }

    /// A drag onto Starred goes through `starThread`, which is a separate route from the row star and
    /// never got either of its fixes: it armed no undo, and it took the newest message outright, so
    /// the star landed on a trashed draft and the row stayed hollow. The next click then found
    /// STARRED present and silently removed it, which is the GRE-427 Critical returning.
    func testDraggingAThreadOntoStarredIsUndoableAndLandsWhereTheRowCanShowIt() async throws {
        let s = try await store()
        try await s.upsertLabels([Label(id: "STARRED", name: "STARRED", type: "system")])
        try await s.upsertMessages([Message(id: "d1", threadId: "t1", sender: "me@x.com", subject: "S",
                                            internalDate: Date(timeIntervalSince1970: 9))])   // newest
        try await s.upsertMessageLabels([MessageLabel(messageId: "d1", labelId: "DRAFT"),
                                         MessageLabel(messageId: "d1", labelId: "TRASH")])
        let c = await coordinator(s)

        await c.applyLabel(.thread("t1"), labelID: "STARRED")

        let draft = try await s.labelIDs(forMessage: "d1")
        XCTAssertFalse(draft.contains("STARRED"), "the star landed on a trashed draft")
        let visible = try await labels(s)
        XCTAssertTrue(visible.contains("STARRED"), "nothing the row unions over got the star")

        await c.undo()

        let unstarred = try await labels(s)
        XCTAssertFalse(unstarred.contains("STARRED"), "⌘Z did nothing after a drag onto Starred")
    }

    /// The visible-message rule INVERTS in the Trash, and applying it unchanged there is the same
    /// invisible write it exists to prevent. Trash lists a thread BECAUSE a message is trashed, so the
    /// row there unions over exactly the trashed messages: a star written to the live sibling would
    /// never fill in.
    func testStarringAThreadInsideTheTrashLandsOnATrashedMessage() async throws {
        let s = try await store()
        try await s.upsertLabels([Label(id: "STARRED", name: "STARRED", type: "system")])
        try await s.upsertMessages([Message(id: "d1", threadId: "t1", sender: "me@x.com", subject: "S",
                                            internalDate: Date(timeIntervalSince1970: 9))])
        try await s.upsertMessageLabels([MessageLabel(messageId: "d1", labelId: "TRASH")])
        let c = await coordinator(s)
        await c.select(item: .systemLabel(id: "TRASH", name: "Trash"))

        await c.toggleStar(.thread("t1"))

        let trashed = try await s.labelIDs(forMessage: "d1")
        XCTAssertTrue(trashed.contains("STARRED"), "the star went somewhere the Trash row cannot show")
        let live = try await labels(s)
        XCTAssertFalse(live.contains("STARRED"))
    }

    /// Recategorize, made undoable on the founder's ask (2026-09-22). It was already a plain label
    /// delta, so nothing was being thrown away; what it needed was the per-message inverse, because
    /// the forward write names all four other categories in `remove:` and a swapped inverse would add
    /// every one of them back.
    func testUndoingARecategorizeRestoresOnlyThePreviousTab() async throws {
        let s = try await store()
        try await s.upsertLabels(MailCategory.allCases.map { Label(id: $0.labelID, name: $0.labelID,
                                                                   type: "system") })
        try await s.upsertMessageLabels([MessageLabel(messageId: "m1", labelId: "CATEGORY_PERSONAL")])
        let c = await coordinator(s)

        await c.recategorize(.thread("t1"), to: .promotions)
        let moved = try await labels(s)
        XCTAssertTrue(moved.contains("CATEGORY_PROMOTIONS"))
        XCTAssertFalse(moved.contains("CATEGORY_PERSONAL"))

        await c.undo()

        let after = try await labels(s)
        XCTAssertTrue(after.contains("CATEGORY_PERSONAL"), "the previous tab was not restored")
        XCTAssertFalse(after.contains("CATEGORY_PROMOTIONS"), "the new tab survived its undo")
        XCTAssertFalse(after.contains("CATEGORY_SOCIAL"),
                       "the undo added back a category the message had never been in")
    }

    // MARK: scoped re-review of the fixes, 2026-09-22

    /// The half of the Critical that the move-to-Inbox case does not reach. That one pins the
    /// `removed:` filter; this pins `added:`. A thread-level label is written to every message, and
    /// the inverse must not strip it from one that carried it beforehand.
    func testUndoingALabelLeavesItOnAMessageThatAlreadyCarriedIt() async throws {
        let s = try await store()
        try await s.upsertMessages([Message(id: "m2", threadId: "t1", sender: "b@x.com", subject: "S",
                                            internalDate: Date(timeIntervalSince1970: 2))])
        try await s.upsertMessageLabels([MessageLabel(messageId: "m1", labelId: "WORK"),
                                         MessageLabel(messageId: "m2", labelId: "INBOX")])
        let c = await coordinator(s)

        await c.applyLabel(.thread("t1"), label: .primary("WORK"))
        await c.undo()

        let m1 = try await s.labelIDs(forMessage: "m1")
        XCTAssertTrue(m1.contains("WORK"), "the undo stripped a label the message had before the action")
        let m2 = try await s.labelIDs(forMessage: "m2")
        XCTAssertFalse(m2.contains("WORK"), "the label the action DID add survived its undo")
    }

    /// The narrowing itself, which the two star tests above do not exercise because they start from a
    /// thread with nothing starred. Here the star exists and the row cannot show it, so reading
    /// "already starred" over every message answers a question the row is not asking: the press would
    /// clear an invisible star and leave the row hollow. That is GRE-427's Critical.
    func testStarringAThreadWhoseOnlyStarIsInvisibleFillsTheRowRatherThanClearingIt() async throws {
        let s = try await store()
        try await s.upsertLabels([Label(id: "STARRED", name: "STARRED", type: "system")])
        try await s.upsertMessages([Message(id: "d1", threadId: "t1", sender: "me@x.com", subject: "S",
                                            internalDate: Date(timeIntervalSince1970: 9))])
        try await s.upsertMessageLabels([MessageLabel(messageId: "d1", labelId: "DRAFT"),
                                         MessageLabel(messageId: "d1", labelId: "TRASH"),
                                         MessageLabel(messageId: "d1", labelId: "STARRED")])
        let c = await coordinator(s)
        await c.select(item: .systemLabel(id: "INBOX", name: "Inbox"))
        XCTAssertEqual(c.list.rows.first { $0.id == .thread("t1") }?.isStarred, false,
                       "the row already showed the invisible star, so this proves nothing")

        await c.toggleStar(.thread("t1"))

        let visible = try await labels(s)
        XCTAssertTrue(visible.contains("STARRED"), "the press cleared an invisible star instead of filling the row")
        XCTAssertEqual(c.list.rows.first { $0.id == .thread("t1") }?.isStarred, true)
    }

    /// The same narrowing on the drag route, which is a separate implementation.
    func testDroppingAThreadWhoseOnlyStarIsInvisibleStillStarsSomethingVisible() async throws {
        let s = try await store()
        try await s.upsertLabels([Label(id: "STARRED", name: "STARRED", type: "system")])
        try await s.upsertMessages([Message(id: "d1", threadId: "t1", sender: "me@x.com", subject: "S",
                                            internalDate: Date(timeIntervalSince1970: 9))])
        try await s.upsertMessageLabels([MessageLabel(messageId: "d1", labelId: "DRAFT"),
                                         MessageLabel(messageId: "d1", labelId: "TRASH"),
                                         MessageLabel(messageId: "d1", labelId: "STARRED")])
        let c = await coordinator(s)

        await c.applyLabel(.thread("t1"), labelID: "STARRED")

        let visible = try await labels(s)
        XCTAssertTrue(visible.contains("STARRED"), "the drop found an invisible star and did nothing")
    }

    /// Trashing something already in the Trash changes nothing, so it must arm nothing. It used to
    /// claim it had added TRASH, and the undo that claim armed put the message back with no labels at
    /// all: reachable only through All Mail, on the wire as well as locally.
    func testTrashingAnAlreadyTrashedMessageArmsNoUndo() async throws {
        let s = try await store()
        try await s.applyLabelChange(messageID: "m1", add: ["TRASH"], remove: ["INBOX"])
        let c = await coordinator(s)

        await c.trash(.message("m1"))

        XCTAssertNil(c.pendingUndo, "a no-op trash armed an undo")
        await c.undo()   // and pressing ⌘Z anyway must not strand the message
        let after = try await labels(s)
        XCTAssertTrue(after.contains("TRASH"), "the message was lifted out of the Trash by an undo of nothing")
    }

    /// A search launched from the Trash still shows rows built the ordinary way, so the store must be
    /// told the ordinary rule. Two predicates for "is this the Trash" disagreed on exactly this case.
    func testStarringASearchHitWhileTrashIsSelectedLandsOnAVisibleMessage() async throws {
        actor OneHit: Searching {
            let id: String
            init(id: String) { self.id = id }
            func search(_ query: String, localOnly: Bool, accounts: Set<String>) async throws -> SearchOutcome {
                SearchOutcome(messages: [MessageRef(accountId: Account.migratedID, id: id)], truncatedAt: nil)
            }
        }
        let s = try await store()
        try await s.upsertLabels([Label(id: "STARRED", name: "STARRED", type: "system")])
        try await s.upsertMessages([Message(id: "d1", threadId: "t1", sender: "me@x.com", subject: "S",
                                            internalDate: Date(timeIntervalSince1970: 9))])
        try await s.upsertMessageLabels([MessageLabel(messageId: "d1", labelId: "DRAFT"),
                                         MessageLabel(messageId: "d1", labelId: "TRASH")])
        let c = MailboxCoordinator(store: s, flush: FakeFlush(), search: OneHit(id: "m1"))
        await c.start()
        await c.select(item: .systemLabel(id: "TRASH", name: "Trash"))
        await c.submitSearch("anything")

        await c.toggleStar(.thread("t1"))

        let draft = try await s.labelIDs(forMessage: "d1")
        XCTAssertFalse(draft.contains("STARRED"), "the star landed on a message the search row cannot show")
        let visible = try await labels(s)
        XCTAssertTrue(visible.contains("STARRED"))
    }

    // MARK: the Undo button on the status line (founder, 2026-11-10)

    /// Archiving offers Undo beside "Archived"; pressing it puts the conversation back.
    func testArchivingOffersUndoOnTheStatusLine() async throws {
        let s = try await store(); let c = await coordinator(s)
        await c.archive(.thread("t1"))
        let button = try XCTUnwrap(c.statusButton, "no Undo on the status line after Archive")
        XCTAssertEqual(button.title, "Undo")
        XCTAssertEqual(button.message, "Archived")
        XCTAssertFalse(button.prominent, "the prominent slot is Undo Send's")
        button.run()
        for _ in 0..<1000 where try await !labels(s).contains("INBOX") { try await Task.sleep(for: .milliseconds(10)) }
        let now = try await labels(s)
        XCTAssertTrue(now.contains("INBOX"), "the status line's Undo did not put it back")
        XCTAssertNil(c.statusAction, "the button stayed after its undo was taken")
    }

    /// Review L5 (2026-11-11): beside another line (a failure, another action) the Undo would read as
    /// acting on that line, so it waits until its own line is back.
    func testUndoHidesBesideAnotherLine() async throws {
        let s = try await store(); let c = await coordinator(s)
        await c.archive(.thread("t1"))
        XCTAssertEqual(c.statusButton?.title, "Undo")
        c.showStatus("Couldn't move 1 conversation. Gmail refused it.")
        XCTAssertNil(c.statusButton, "Undo sat beside a line that was not its own")
        XCTAssertNotNil(c.statusAction, "the undo itself is still on offer (and on ⌘Z)")
    }

    func testMovingToTrashOffersUndoToo() async throws {
        let s = try await store(); let c = await coordinator(s)
        await c.trash(.thread("t1"))
        XCTAssertEqual(c.statusButton?.message, "Moved to Trash")
    }

    /// Founder, 2026-12-17 ("keep the count"): after the 1.2 s confirmation clears, the line beside Undo
    /// was the bare "Moved to Trash", so a drop of three read like a drop of one for most of the window.
    /// The action's own confirmation now stays beside Undo for as long as Undo is offered.
    func testUndoKeepsTheCountAfterTheConfirmationClears() async throws {
        let s = try await store()
        try await s.upsertThreads([Thread(id: "t2"), Thread(id: "t3")])
        try await s.upsertMessages([
            Message(id: "m2", threadId: "t2", sender: "a@b.com", subject: "S2", internalDate: Date(timeIntervalSince1970: 2)),
            Message(id: "m3", threadId: "t3", sender: "a@b.com", subject: "S3", internalDate: Date(timeIntervalSince1970: 3)),
        ])
        try await s.upsertMessageLabels([MessageLabel(messageId: "m2", labelId: "INBOX"),
                                         MessageLabel(messageId: "m3", labelId: "INBOX")])
        let c = MailboxCoordinator(store: s, flush: FakeFlush(), statusDuration: .milliseconds(20))
        await c.start()
        await c.trash([.thread("t1"), .thread("t2"), .thread("t3")])
        XCTAssertEqual(c.statusMessage, "Moved 3 conversations to Trash")
        await c.statusClearTask?.value
        XCTAssertNil(c.statusMessage, "the confirmation never cleared")
        let button = try XCTUnwrap(c.statusButton, "Undo went away with the confirmation")
        XCTAssertEqual(button.message, "Moved 3 conversations to Trash")
    }

    /// A failure is not the action's confirmation, so it never becomes the Undo line.
    func testAFailureLineIsNeverKeptBesideUndo() {
        XCTAssertFalse(MailboxCoordinator.keepsBesideUndo(MailboxCoordinator.storeFailureLine(anyLanded: true)))
        XCTAssertFalse(MailboxCoordinator.keepsBesideUndo(MailboxCoordinator.storeFailureLine(anyLanded: false)))
        XCTAssertTrue(MailboxCoordinator.keepsBesideUndo("Moved 3 conversations to Trash"))
    }

    /// Marking read leaves the mail in view: no button (⌘Z still undoes it).
    func testAnActionThatLeavesMailInViewOffersNoButton() async throws {
        let s = try await store(); let c = await coordinator(s)
        await c.markRead([.thread("t1")], read: true)
        XCTAssertNil(c.statusAction)
    }

    func testTheUndoLineCoversEveryActionThatRemovesMailFromView() {
        for name in ["Archive", "Move to Trash", "Report Spam", "Not Spam", "Move to Inbox", "Move", "Remove Label"] {
            XCTAssertNotNil(MailboxCoordinator.undoLine(forActionNamed: name), name)
        }
        for name in ["Mark as Read", "Mark as Unread", "Star", "Unstar", "Label"] {
            XCTAssertNil(MailboxCoordinator.undoLine(forActionNamed: name), name)
        }
    }
}
