import XCTest
@testable import FarnsworthUI
import MailStore

/// GRE-476 item 1: throwing away a draft from the reading pane, where you find it.
///
/// The founder's decision (2026-09-18) is that this is recoverable, not a permanent `drafts.delete`.
/// A live probe against the real account settled that it works: `messages.trash` on a draft's message
/// succeeds, the draft leaves `drafts.list`, the message reads `["DRAFT", "TRASH"]`, and untrashing it
/// restores the draft with its body intact. So this rides the message-level trash path GRE-448 already
/// built, durable queue included, rather than the compose seam's `deleteDraft`.
@MainActor
final class DraftTrashTests: XCTestCase {
    actor FakeFlush: MutationFlushing {
        func flush() async -> FlushOutcome { FlushOutcome() }
    }

    /// One thread, t1: an ordinary m1 and a draft reply m2.
    private func store() async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertLabels(["INBOX", "UNREAD", "TRASH", "DRAFT"]
            .map { Label(id: $0, name: $0, type: "system") })
        try await s.upsertThreads([Thread(id: "t1")])
        try await s.upsertMessages([
            Message(id: "m1", threadId: "t1", sender: "a@b.com", subject: "S",
                    internalDate: Date(timeIntervalSince1970: 1)),
            Message(id: "m2", threadId: "t1", sender: "me@x.com", subject: "S",
                    internalDate: Date(timeIntervalSince1970: 2)),
        ])
        try await s.upsertMessageLabels([MessageLabel(messageId: "m1", labelId: "INBOX"),
                                         MessageLabel(messageId: "m2", labelId: "DRAFT")])
        return s
    }

    private func coordinator(_ s: MailStore) async -> MailboxCoordinator {
        let c = MailboxCoordinator(store: s, flush: FakeFlush())
        await c.start()
        await c.reading.load(.thread("t1"), accounts: [Account.migratedID])
        return c
    }

    private func labels(_ s: MailStore, _ messageID: String) async throws -> Set<String> {
        try await s.labelIDs(forMessage: messageID)
    }

    // MARK: - The confirmation

    func testAskingDoesNotTrashAnything() async throws {
        let s = try await store()
        let c = await coordinator(s)
        c.requestTrashDraft(messageID: "m2")
        XCTAssertEqual(c.draftPendingTrash, "m2")
        let after = try await labels(s, "m2")
        XCTAssertFalse(after.contains("TRASH"))
        let queued = try await s.pendingMutations()
        XCTAssertEqual(queued.count, 0, "nothing is queued for Gmail until you confirm")
    }

    /// GRE-440 lesson 2: menu accelerators fire OVER a document-modal dialog, and Cocoa maps ⌘⌫ to
    /// `deleteToBeginningOfLine`. Without this, ⌘⌫ while "Move this draft to Trash?" is up would trash
    /// the whole conversation behind it.
    func testTheConfirmationCountsAsAModalPresentation() async throws {
        let s = try await store()
        let c = await coordinator(s)
        XCTAssertFalse(c.isModalPresented)
        c.requestTrashDraft(messageID: "m2")
        XCTAssertTrue(c.isModalPresented)
        c.cancelTrashDraft()
        XCTAssertFalse(c.isModalPresented)
    }

    func testCancellingLeavesTheDraftAlone() async throws {
        let s = try await store()
        let c = await coordinator(s)
        c.requestTrashDraft(messageID: "m2")
        c.cancelTrashDraft()
        XCTAssertNil(c.draftPendingTrash)
        let after = try await labels(s, "m2")
        XCTAssertFalse(after.contains("TRASH"))
        XCTAssertEqual(c.reading.messages.map(\.id), ["m1", "m2"])
    }

    // MARK: - Confirming

    func testConfirmingTrashesThatDraftAndQueuesItForGmail() async throws {
        let s = try await store()
        let c = await coordinator(s)
        c.requestTrashDraft(messageID: "m2")
        await c.confirmTrashDraft()
        XCTAssertNil(c.draftPendingTrash)
        let after = try await labels(s, "m2")
        XCTAssertTrue(after.contains("TRASH"))
        let queued = try await s.pendingMutations()
        XCTAssertEqual(queued.map(\.messageId), ["m2"], "the draft only, never its thread")
        XCTAssertEqual(queued.first?.operation, "trash")
    }

    func testConfirmingLeavesTheRestOfTheConversationAlone() async throws {
        let s = try await store()
        let c = await coordinator(s)
        c.requestTrashDraft(messageID: "m2")
        await c.confirmTrashDraft()
        let sibling = try await labels(s, "m1")
        XCTAssertFalse(sibling.contains("TRASH"))
    }

    /// The visible half. `applyStoreChange` only refreshes stars and chips, and `clearReadingIfSelected`
    /// cannot fire here because the selection is the THREAD while the target is one message, so without
    /// an explicit removal the trashed draft would sit in the pane until the conversation was reopened.
    func testConfirmingRemovesTheDraftFromTheOpenConversation() async throws {
        let s = try await store()
        let c = await coordinator(s)
        c.requestTrashDraft(messageID: "m2")
        await c.confirmTrashDraft()
        XCTAssertEqual(c.reading.messages.map(\.id), ["m1"])
    }

    /// A reload has to agree with the optimistic removal, or the row comes back on the next refresh.
    func testTheDraftStaysGoneAfterAReload() async throws {
        let s = try await store()
        let c = await coordinator(s)
        c.requestTrashDraft(messageID: "m2")
        await c.confirmTrashDraft()
        await c.reading.load(.thread("t1"), accounts: [Account.migratedID])
        XCTAssertEqual(c.reading.messages.map(\.id), ["m1"])
    }

    /// The defect this shape exists to prevent. Confirming in the dialog ALSO dismisses it, which clears
    /// `draftPendingTrash` through the presentation binding, and that lands before the confirm task's
    /// body runs. A `trashDraft` that re-read the pending id would find nil and silently do nothing,
    /// which is exactly how GRE-469's Discard shipped as a no-op. Deleting the `messageID` parameter and
    /// reading the pending id instead fails this test.
    func testTrashingWorksEvenAfterTheDialogHasClearedThePendingDraft() async throws {
        let s = try await store()
        let c = await coordinator(s)
        c.requestTrashDraft(messageID: "m2")
        c.cancelTrashDraft()   // what the dialog's own dismissal does
        await c.trashDraft(messageID: "m2", accountID: Account.migratedID)
        let after = try await labels(s, "m2")
        XCTAssertTrue(after.contains("TRASH"))
        XCTAssertEqual(c.reading.messages.map(\.id), ["m1"])
    }

    // MARK: - The draft must actually leave the Drafts mailbox

    /// The whole promise of the feature. Gmail keeps BOTH labels on a trashed draft, so a plain label
    /// join kept listing it in Drafts forever. Clicking that ghost row reopened the discarded draft, and
    /// because `resolveDraftID` no longer finds it in Gmail's `drafts.list`, one keystroke of autosave
    /// would `createDraft` the thrown-away content straight back (founder report and whole-branch
    /// review, 2026-09-18).
    func testATrashedDraftLeavesTheDraftsMailbox() async throws {
        let s = try await store()
        let c = await coordinator(s)
        var drafts = try await s.threadSummaries(inLabel: "DRAFT", accounts: [Account.migratedID])
        XCTAssertEqual(drafts.map(\.id), ["t1"], "precondition: the draft is listed before it is trashed")
        c.requestTrashDraft(messageID: "m2")
        await c.confirmTrashDraft()
        drafts = try await s.threadSummaries(inLabel: "DRAFT", accounts: [Account.migratedID])
        XCTAssertEqual(drafts, [], "a thrown-away draft must not keep its Drafts row")
    }

    func testATrashedDraftLeavesTheDraftsMailboxInMessageModeToo() async throws {
        let s = try await store()
        let c = await coordinator(s)
        c.requestTrashDraft(messageID: "m2")
        await c.confirmTrashDraft()
        let rows = try await s.messageSummaries(inLabel: "DRAFT", accounts: [Account.migratedID])
        XCTAssertEqual(rows.map(\.id), [])
    }

    /// The Trash mailbox is exempt from the exclusion, or it would hide the only thing it exists to show.
    func testTheTrashMailboxStillListsTheTrashedDraft() async throws {
        let s = try await store()
        let c = await coordinator(s)
        c.requestTrashDraft(messageID: "m2")
        await c.confirmTrashDraft()
        let trash = try await s.threadSummaries(inLabel: "TRASH", accounts: [Account.migratedID])
        XCTAssertEqual(trash.map(\.id), ["t1"])
    }

    // MARK: - Threading off (GRE-448)

    /// The path two comments used to deny existed. With threading off the selection IS the message being
    /// trashed, so `applyStoreChange`'s `clearReadingIfSelected` DOES fire and clears the pane outright.
    /// The whole suite had only ever driven the `.thread` path, so that branch was never exercised here
    /// (whole-branch review, 2026-09-18).
    func testTrashingADraftWithThreadingOffClearsThePane() async throws {
        let s = try await store()
        let c = await coordinator(s)
        await c.setListMode(.messages)
        await c.select(.message("m2"))
        XCTAssertEqual(c.selectedTarget, .message("m2"), "precondition: the selection is the message")
        XCTAssertEqual(c.reading.messages.map(\.id), ["m2"], "precondition: the pane holds that message")
        await c.trashDraft(messageID: "m2", accountID: Account.migratedID)
        let after = try await labels(s, "m2")
        XCTAssertTrue(after.contains("TRASH"))
        XCTAssertEqual(c.reading.messages, [], "the pane held only the trashed message, so it clears")
        XCTAssertNil(c.selectedTarget)
    }

    // MARK: - GRE-481: putting it back

    /// The half of the founder's "recoverable" decision that turned out never to have been built.
    func testPutBackClearsTrashAndReturnsTheDraftToDrafts() async throws {
        let s = try await store()
        let c = await coordinator(s)
        c.requestTrashDraft(messageID: "m2")
        await c.confirmTrashDraft()
        var drafts = try await s.threadSummaries(inLabel: "DRAFT", accounts: [Account.migratedID])
        XCTAssertEqual(drafts, [], "precondition: the draft has left Drafts")

        await c.perform(.putBack, on: .thread("t1"))

        let after = try await labels(s, "m2")
        XCTAssertFalse(after.contains("TRASH"))
        XCTAssertTrue(after.contains("DRAFT"), "restoring must not cost the draft its DRAFT label")
        drafts = try await s.threadSummaries(inLabel: "DRAFT", accounts: [Account.migratedID])
        XCTAssertEqual(drafts.map(\.id), ["t1"], "and it is listed in Drafts again")
    }

    /// The other direction of the same pair, so the dispatch cannot be wired to one op for both.
    func testTheTrashDirectionStillTrashes() async throws {
        let s = try await store()
        let c = await coordinator(s)
        await c.perform(.trash, on: .message("m2"))
        let after = try await labels(s, "m2")
        XCTAssertTrue(after.contains("TRASH"))
    }

    /// Restoring a message that is NOT in the trash must not invent an Inbox membership for it. A draft
    /// never carried INBOX, and the reverted-mutation path is already known to add it (GRE-476 review
    /// M4), so this pins that the restore path itself does not.
    func testPutBackDoesNotAddInbox() async throws {
        let s = try await store()
        let c = await coordinator(s)
        c.requestTrashDraft(messageID: "m2")
        await c.confirmTrashDraft()
        await c.perform(.putBack, on: .thread("t1"))
        let after = try await labels(s, "m2")
        XCTAssertFalse(after.contains("INBOX"), "a draft has no business in the Inbox")
    }

    /// The founder's exact flow, end to end: trash the draft from the conversation, then Put Back on the
    /// THREAD (which is what the Trash mailbox's row targets), and check every list the result lands in.
    /// Filed because they reported seeing it appear in the Inbox before settling into Drafts.
    func testPutBackFromTheThreadLandsInDraftsAndNotTheInbox() async throws {
        let s = try await store()
        let c = await coordinator(s)
        c.requestTrashDraft(messageID: "m2")
        await c.confirmTrashDraft()

        await c.perform(.putBack, on: .thread("t1"))

        let draftLabels = try await labels(s, "m2")
        XCTAssertEqual(draftLabels, ["DRAFT"], "the draft carries DRAFT and nothing else")
        let originalLabels = try await labels(s, "m1")
        XCTAssertEqual(originalLabels, ["INBOX"], "and its sibling is untouched")

        let drafts = try await s.threadSummaries(inLabel: "DRAFT", accounts: [Account.migratedID])
        XCTAssertEqual(drafts.map(\.id), ["t1"], "it is in Drafts immediately, not after a sync")
        let trash = try await s.threadSummaries(inLabel: "TRASH", accounts: [Account.migratedID])
        XCTAssertEqual(trash, [], "and it has left Trash")
    }

    /// Thread-level untrash must not queue a wire call for a message that was never trashed. Every such
    /// row is a `messages.untrash` Gmail no-ops, and each one also upserts INBOX locally, which is how a
    /// restore can touch labels on messages the user never trashed.
    func testPutBackOnlyTouchesTheMessagesThatWereActuallyTrashed() async throws {
        let s = try await store()
        let c = await coordinator(s)
        c.requestTrashDraft(messageID: "m2")
        await c.confirmTrashDraft()
        _ = try await s.pendingMutations()   // the trash row

        await c.perform(.putBack, on: .thread("t1"))

        let untrashRows = try await s.pendingMutations().filter { $0.operation == "untrash" }
        XCTAssertEqual(untrashRows.map(\.messageId), ["m2"],
                       "only the trashed draft, never its untrashed sibling")
    }

    // MARK: - Putting back from inside the Trash mailbox

    /// Founder question, 2026-09-18: restoring a draft from the reading pane while sitting in Trash
    /// dropped the row from the list but left the message in the pane, stranding them on a conversation
    /// whose row no longer existed. The rule this codebase already had says it should clear: `trash` and
    /// `untrash` both pass `clearReadingIfSelected` because the thread just left the mailbox. It did not
    /// fire here only because the TARGET is one message while the SELECTION is its thread.
    func testPuttingADraftBackFromTheTrashMailboxClearsThePane() async throws {
        let s = try await store()
        let c = await coordinator(s)
        c.requestTrashDraft(messageID: "m2")
        await c.confirmTrashDraft()
        await c.select(item: .systemLabel(id: "TRASH", name: "Trash"))
        await c.select(.thread("t1"))
        XCTAssertEqual(c.reading.messages.map(\.id), ["m2"], "precondition: Trash shows the trashed draft")

        await c.putBackDraft(messageID: "m2", accountID: Account.migratedID)

        let after = try await labels(s, "m2")
        XCTAssertFalse(after.contains("TRASH"))
        XCTAssertEqual(c.reading.messages, [], "the pane clears rather than stranding a gone row")
        XCTAssertNil(c.selectedTarget)
    }

    /// The mirror: restoring from anywhere else must NOT clear the pane, because the conversation is
    /// still there and still worth reading. Only the draft's own row changes.
    func testPuttingADraftBackFromElsewhereLeavesTheConversationOpen() async throws {
        let s = try await store()
        let c = await coordinator(s)
        c.requestTrashDraft(messageID: "m2")
        await c.confirmTrashDraft()
        await c.select(item: .systemLabel(id: "INBOX", name: "Inbox"))
        await c.select(.thread("t1"))
        XCTAssertEqual(c.reading.messages.map(\.id), ["m1"], "precondition: Inbox hides the trashed draft")

        await c.putBackDraft(messageID: "m2", accountID: Account.migratedID)

        let after = try await labels(s, "m2")
        XCTAssertFalse(after.contains("TRASH"))
        XCTAssertEqual(c.selectedTarget, .thread("t1"), "the conversation stays open")
        XCTAssertFalse(c.reading.messages.isEmpty)
    }

    // MARK: - The stuck-modal hazard

    /// `isModalPresented` gates New Message, Search Mail, Go to Folder, ⌘1…⌘9 and the whole Message menu.
    /// The dialog is hosted inside the conversation view, which is not rendered when the pane is empty,
    /// so a pending id that outlived its presenter left every one of those dead for the rest of the
    /// session with no dialog on screen to cancel (whole-branch review, 2026-09-18).
    func testAPendingDraftStopsBlockingTheMenusOnceThePaneIsEmpty() async throws {
        let s = try await store()
        let c = await coordinator(s)
        c.requestTrashDraft(messageID: "m2")
        XCTAssertTrue(c.isModalPresented)
        c.reading.clear()
        XCTAssertNil(c.draftPendingTrash, "a draft the pane no longer shows is not pending")
        XCTAssertFalse(c.isModalPresented)
    }

    // MARK: - GRE-443: modals a view owns

    /// The reading pane's download-failed alert takes the window modally but lives as `@State` inside a
    /// private chip view, so it could not join `isModalPresented` the way the compose sheet did. Every
    /// menu accelerator stayed live over it, including the delete key Cocoa also maps to
    /// `deleteToBeginningOfLine`.
    func testAViewOwnedModalBlocksTheMenusWhileItIsUp() async throws {
        let s = try await store()
        let c = await coordinator(s)
        XCTAssertFalse(c.isModalPresented)

        c.viewDidPresentModal()
        XCTAssertTrue(c.isModalPresented)

        c.viewDidDismissModal()
        XCTAssertFalse(c.isModalPresented)
    }

    /// A COUNT, not a flag. Two attachment chips can each have their own alert state, and a flag would
    /// be cleared by whichever dismissed first, unblocking the menus while one was still up.
    func testTwoOverlappingViewModalsBothHaveToClose() async throws {
        let s = try await store()
        let c = await coordinator(s)
        c.viewDidPresentModal()
        c.viewDidPresentModal()

        c.viewDidDismissModal()
        XCTAssertTrue(c.isModalPresented, "one is still up")

        c.viewDidDismissModal()
        XCTAssertFalse(c.isModalPresented)
    }

    /// Clamped at zero. An unbalanced dismiss must not drive the count negative, because a later
    /// present would then fail to block and, worse, a deeper negative could wedge the menus off.
    func testAnUnbalancedDismissCannotWedgeTheMenus() async throws {
        let s = try await store()
        let c = await coordinator(s)
        c.viewDidDismissModal()
        c.viewDidDismissModal()

        c.viewDidPresentModal()
        XCTAssertTrue(c.isModalPresented, "the next real modal still blocks")
    }

    func testConfirmingWithNothingPendingDoesNothing() async throws {
        let s = try await store()
        let c = await coordinator(s)
        await c.confirmTrashDraft()
        let after = try await labels(s, "m2")
        XCTAssertFalse(after.contains("TRASH"))
        let queued = try await s.pendingMutations()
        XCTAssertEqual(queued.count, 0)
    }
}
