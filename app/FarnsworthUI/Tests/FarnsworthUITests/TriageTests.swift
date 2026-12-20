import XCTest
@testable import FarnsworthUI
import MailStore

@MainActor
final class TriageTests: XCTestCase {
    actor FakeFlush: MutationFlushing {
        private(set) var flushes = 0
        func flush() async -> FlushOutcome { flushes += 1; return FlushOutcome() }
        func reset() { flushes = 0 }
    }

    /// Records whether two flushes were ever in flight at once. An actor is re-entrant across its own
    /// suspension points, so the `await` below genuinely lets a second call observe `inFlight`.
    actor OverlapDetectingFlush: MutationFlushing {
        private var inFlight = false
        private(set) var sawOverlap = false
        private(set) var flushes = 0
        func flush() async -> FlushOutcome {
            flushes += 1
            if inFlight { sawOverlap = true }
            inFlight = true
            try? await Task.sleep(for: .milliseconds(10))
            inFlight = false
            return FlushOutcome()
        }
    }

    private func inboxStore() async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertLabels([Label(id: "INBOX", name: "INBOX", type: "system"),
                                  Label(id: "UNREAD", name: "UNREAD", type: "system"),
                                  Label(id: "STARRED", name: "STARRED", type: "system")])
        try await s.upsertThreads([Thread(id: "t1")])
        try await s.upsertMessages([Message(id: "m1", threadId: "t1", sender: "a@b.com",
                                            subject: "S", internalDate: Date(timeIntervalSince1970: 1))])
        try await s.upsertMessageLabels([MessageLabel(messageId: "m1", labelId: "INBOX"),
                                         MessageLabel(messageId: "m1", labelId: "UNREAD")])
        return s
    }

    func testArchiveRemovesInboxClearsReadingEnqueuesAndFlushes() async throws {
        let s = try await inboxStore()
        let flush = FakeFlush()
        let c = MailboxCoordinator(store: s, flush: flush)
        await c.start()
        await c.select(.thread("t1"))
        XCTAssertEqual(c.list.rows.count, 1)
        await flush.reset()   // isolate the archive flush from the mark-read-on-open flush select just did

        await c.archive(.thread("t1"))

        XCTAssertTrue(c.list.rows.isEmpty)                 // left INBOX -> gone from the Inbox list
        XCTAssertNil(c.selectedTarget)                   // reading pane cleared
        let pend = try await s.pendingMutations()
        XCTAssertTrue(pend.contains { $0.removeLabelIDs.contains("INBOX") })
        let n = await flush.flushes
        XCTAssertEqual(n, 1)                               // archive flushed once (awaited, not backgrounded)
    }

    func testTrashRemovesFromInboxClearsReadingAndFlushes() async throws {
        let s = try await inboxStore()
        try await s.upsertLabels([Label(id: "TRASH", name: "TRASH", type: "system")])   // FK for the TRASH label row
        let flush = FakeFlush()
        let c = MailboxCoordinator(store: s, flush: flush)
        await c.start()
        await c.select(.thread("t1"))
        await flush.reset()   // isolate the trash flush from the mark-read-on-open flush

        await c.trash(.thread("t1"))

        XCTAssertTrue(c.list.rows.isEmpty)                 // left INBOX -> gone from the Inbox list
        XCTAssertNil(c.selectedTarget)                   // reading pane cleared
        let pend = try await s.pendingMutations()
        XCTAssertTrue(pend.contains { $0.operation == "trash" })   // operation-discriminated, not a label mutate
        let n = await flush.flushes
        XCTAssertEqual(n, 1)                               // trashed via one awaited flush
    }

    func testMoveToAppliesLabelRemovesInboxClearsReadingAndFlushes() async throws {
        let s = try await inboxStore()
        try await s.upsertLabels([Label(id: "WORK", name: "Work", type: "user")])   // FK for the label row
        let flush = FakeFlush()
        let c = MailboxCoordinator(store: s, flush: flush)
        await c.start()
        await c.select(.thread("t1"))
        await flush.reset()

        await c.moveTo(.thread("t1"), label: .primary("WORK"))

        XCTAssertTrue(c.list.rows.isEmpty)                 // "move" removes INBOX -> gone from the Inbox list
        XCTAssertNil(c.selectedTarget)                   // reading cleared
        let pend = try await s.pendingMutations()
        XCTAssertTrue(pend.contains { $0.addLabelIDs.contains("WORK") && $0.removeLabelIDs.contains("INBOX") })
        let n = await flush.flushes
        XCTAssertEqual(n, 1)
    }

    /// GRE-392, the defect this slice exists for: from a LABEL view, "Move to" was a copy. Viewing
    /// Personal and moving to Work added Work, removed an INBOX that was not there, and left the
    /// thread in Personal as well, so it ended up in both.
    func testMovingOutOfALabelViewRemovesThatLabel() async throws {
        let s = try await inboxStore()
        try await s.upsertLabels([Label(id: "WORK", name: "Work", type: "user"),
                                  Label(id: "PERS", name: "Personal", type: "user")])
        try await s.upsertMessageLabels([MessageLabel(messageId: "m1", labelId: "PERS")])
        let c = MailboxCoordinator(store: s, flush: FakeFlush())
        await c.start()
        await c.select(item: .userLabel(UserLabel(account: Account.migratedID, labelID: "PERS", name: "Personal")))
        await c.select(.thread("t1"))

        await c.moveTo(.thread("t1"), label: .primary("WORK"))

        let pend = try await s.pendingMutations()
        XCTAssertTrue(pend.contains { $0.addLabelIDs.contains("WORK") && $0.removeLabelIDs.contains("PERS") },
                      "the source label survived, so the move was a copy")
        let labels = try await s.labelIDs(forMessage: "m1")
        XCTAssertTrue(labels.contains("WORK"))
        XCTAssertFalse(labels.contains("PERS"), "the thread is still in the label it was moved out of")
    }

    /// The Inbox path is unchanged, which is what makes the rule above safe to add: removing a label
    /// that is not present is a Gmail no-op, so only the label view gained a removal.
    func testMovingOutOfTheInboxStillRemovesOnlyInbox() async throws {
        let s = try await inboxStore()
        try await s.upsertLabels([Label(id: "WORK", name: "Work", type: "user")])
        let c = MailboxCoordinator(store: s, flush: FakeFlush())
        await c.start()
        await c.select(item: .systemLabel(id: "INBOX", name: "Inbox"))
        await c.select(.thread("t1"))

        await c.moveTo(.thread("t1"), label: .primary("WORK"))

        let pend = try await s.pendingMutations()
        let move = try XCTUnwrap(pend.first { $0.addLabelIDs.contains("WORK") })
        XCTAssertEqual(Set(move.removeLabelIDs), ["INBOX"])
    }

    /// Belt to `MoveDestinations`' braces. Nothing offers a move to the label on screen, but if
    /// anything ever did, removing and re-adding one label in a single modify is not defined to
    /// favour the add.
    func testMovingToTheLabelYouAreViewingDoesNotStripIt() async throws {
        let s = try await inboxStore()
        try await s.upsertLabels([Label(id: "PERS", name: "Personal", type: "user")])
        try await s.upsertMessageLabels([MessageLabel(messageId: "m1", labelId: "PERS")])
        let c = MailboxCoordinator(store: s, flush: FakeFlush())
        await c.start()
        await c.select(item: .userLabel(UserLabel(account: Account.migratedID, labelID: "PERS", name: "Personal")))
        await c.select(.thread("t1"))

        await c.moveTo(.thread("t1"), label: .primary("PERS"))

        let pend = try await s.pendingMutations()
        let move = try XCTUnwrap(pend.first { $0.addLabelIDs.contains("PERS") })
        XCTAssertFalse(move.removeLabelIDs.contains("PERS"))
    }

    func testToggleStarAddsThenRemoves() async throws {
        let s = try await inboxStore()
        let c = MailboxCoordinator(store: s, flush: FakeFlush())
        await c.start()
        await c.toggleStar(.thread("t1"))
        XCTAssertTrue(try XCTUnwrap(c.list.rows.first { $0.id == .thread("t1") }).isStarred)
        await c.toggleStar(.thread("t1"))
        XCTAssertFalse(try XCTUnwrap(c.list.rows.first { $0.id == .thread("t1") }).isStarred)
    }

    func testRecategorizeAppliesAndFlushes() async throws {
        let s = try await inboxStore()
        try await s.upsertLabels([Label(id: "CATEGORY_SOCIAL", name: "Social", type: "system")])   // FK for the add
        let flush = FakeFlush()
        let c = MailboxCoordinator(store: s, flush: flush)
        await c.start()
        await flush.reset()

        await c.recategorize(.thread("t1"), to: .social)

        let pend = try await s.pendingMutations()
        XCTAssertTrue(pend.contains { $0.addLabelIDs.contains("CATEGORY_SOCIAL") })   // moved to Social
        let n = await flush.flushes
        XCTAssertEqual(n, 1)                                                          // flushed once
    }

    func testToggleReadTogglesUnread() async throws {
        let s = try await inboxStore()
        let c = MailboxCoordinator(store: s, flush: FakeFlush())
        await c.start()
        XCTAssertTrue(try XCTUnwrap(c.list.rows.first).isUnread)
        await c.toggleRead(.thread("t1"))
        XCTAssertFalse(try XCTUnwrap(c.list.rows.first).isUnread)   // marked read
    }

    func testSelectingUnreadThreadMarksItRead() async throws {
        let s = try await inboxStore()
        let flush = FakeFlush()
        let c = MailboxCoordinator(store: s, flush: flush)
        await c.start()
        XCTAssertTrue(try XCTUnwrap(c.list.rows.first).isUnread)     // starts unread
        await c.select(.thread("t1"))
        XCTAssertFalse(try XCTUnwrap(c.list.rows.first).isUnread)    // opening marked it read
        XCTAssertEqual(c.selectedTarget, .thread("t1"))                    // reading pane stays open
        let pend = try await s.pendingMutations()
        XCTAssertTrue(pend.contains { $0.removeLabelIDs.contains("UNREAD") })
        let n = await flush.flushes
        XCTAssertEqual(n, 1)                                        // flushed the mark-read
    }

    func testSelectingAlreadyReadThreadDoesNotFlush() async throws {
        let s = try await inboxStore()
        let flush = FakeFlush()
        let c = MailboxCoordinator(store: s, flush: flush)
        await c.start()
        await c.toggleRead(.thread("t1"))     // mark read first (one flush)
        await flush.reset()
        await c.select(.thread("t1"))         // selecting an already-read thread: no mark-read, no flush
        let n = await flush.flushes
        XCTAssertEqual(n, 0)
    }

    // MARK: - deselect (click into empty list space) reverts the row, without regressing A->B

    func testRequestDeselectClearsSelection() async throws {
        // A genuine deselect (the List reports nil with no following selection) reverts the row so it
        // can't stay stuck showing onSelection white text with no highlight behind it (white-on-white).
        let s = try await inboxStore()
        let c = MailboxCoordinator(store: s, flush: FakeFlush())
        await c.start()
        _ = c.selectFromList(.thread("t1"))
        XCTAssertEqual(c.selectedTarget, .thread("t1"))
        c.requestDeselectFromList()
        await c.deselectTask?.value          // let the deferred clear run
        XCTAssertNil(c.selectedTarget)     // reverted
    }

    func testSelectionArrivingCancelsPendingDeselect() async throws {
        // The A->B move: the List's transient deselect nil is immediately followed by a selection, which
        // must cancel the pending clear so the row does not blink through an unselected state.
        let s = try await inboxStore()
        let c = MailboxCoordinator(store: s, flush: FakeFlush())
        await c.start()
        _ = c.selectFromList(.thread("t1"))
        c.requestDeselectFromList()          // transient nil...
        _ = c.selectFromList(.thread("t2")) // ...immediately followed by the new selection
        await c.deselectTask?.value          // the (cancelled) deferred clear completes
        XCTAssertEqual(c.selectedTarget, .thread("t2"))   // stayed on t2; the deselect was cancelled
    }

    func testRequestDeselectClearsReadingPane() async throws {
        // Apple Mail parity (founder call, 2026-09-09): a genuine deselect returns the reading pane to
        // its "No message selected" empty state, rather than leaving the last-opened thread rendered
        // behind a disabled toolbar. Reverting the ROW alone (the GRE-380 fix) left the pane stale.
        let s = try await inboxStore()
        let c = MailboxCoordinator(store: s, flush: FakeFlush())
        await c.start()
        await c.select(.thread("t1"))
        XCTAssertFalse(c.reading.messages.isEmpty)   // pane populated by the open
        c.requestDeselectFromList()
        await c.deselectTask?.value                  // let the deferred clear run
        XCTAssertTrue(c.reading.messages.isEmpty)    // pane back to the empty state
    }

    func testSelectionArrivingKeepsReadingPane() async throws {
        // Guard on the A->B move: clearing the pane must be subject to the SAME cancellation as the
        // selection clear. Clearing it eagerly (outside the deferred task, or ignoring isCancelled)
        // would blank the pane every time selection moves between two threads.
        let s = try await inboxStore()
        let c = MailboxCoordinator(store: s, flush: FakeFlush())
        await c.start()
        await c.select(.thread("t1"))
        c.requestDeselectFromList()          // transient nil...
        _ = c.selectFromList(.thread("t2")) // ...immediately followed by the new selection
        await c.deselectTask?.value          // the (cancelled) deferred clear completes
        XCTAssertFalse(c.reading.messages.isEmpty)   // pane survived; only the new load may replace it
    }

    func testNoFlushDefaultKeepsPlainInitCompiling() throws {
        _ = { (s: MailStore) in MailboxCoordinator(store: s) }      // must compile
    }

    // NOTE: the GRE-267 coordinator in-flight guard is GONE, along with the two tests that drove it
    // through `ReentrantProbeFlush`. Toggles no longer read their direction from `list.rows` before
    // mutating, so there is no stale-read window to guard: `MailStore.toggleLabel` decides direction
    // inside its own write transaction. The property those tests approximated is now covered directly,
    // and far better, by `ToggleLabelTests.testConcurrentTogglesSerializeAndAlternate` in the foundation
    // suite. The probe itself had to go regardless: re-entering the coordinator from inside `flush()`
    // deadlocks against the flush chain that serializes opposing mutations.

    func testConcurrentTriageActionsNeverOverlapFlushes() async throws {
        // Opposing mutations must reach Gmail in the order they were made, so at most one flush may run
        // at a time. `MutationFlusher` is claim-free because REPEATS of one op are idempotent — that
        // does NOT cover `add STARRED` racing `remove STARRED`. Unchained, the second flush snapshots a
        // mutation the first has sent but not yet deleted, re-sends it, and the two can land out of
        // order: Gmail starred while the store says unstarred, which GRE-290's authoritative ingest
        // then pushes back as the star spontaneously reappearing.
        let s = try await inboxStore()
        let flush = OverlapDetectingFlush()
        let c = MailboxCoordinator(store: s, flush: flush)
        await c.start()

        async let a: Void = c.toggleStar(.thread("t1"))
        async let b: Void = c.toggleStar(.thread("t1"))
        _ = await (a, b)

        let overlapped = await flush.sawOverlap
        XCTAssertFalse(overlapped, "two flushes ran concurrently; opposing mutations can land out of order")
        let n = await flush.flushes
        XCTAssertEqual(n, 2, "both actions still flush — serialized, not dropped")
    }

    /// Lets a test run code at the point `loadOpened` is suspended fetching bodies — the window in
    /// which the user can deselect or open something else.
    final class HookBodyFetch: BodyFetching, @unchecked Sendable {
        var onFetch: (@Sendable () async -> Void)?
        func fetchBody(messageID: String, accountId: String) async { await onFetch?() }
    }

    func testDeselectDuringThreadOpenLeavesThePaneCleared() async throws {
        // Opening a thread suspends on a body fetch (a real network call on first open). If the user
        // deselects during that window, the load must NOT resume and repopulate the pane — that would
        // restore the exact stale-pane state the deselect clear exists to remove, and then mark a
        // deselected thread read.
        let s = try await inboxStore()
        let fetch = HookBodyFetch()
        let c = MailboxCoordinator(store: s, flush: FakeFlush(), bodyFetch: fetch)
        await c.start()
        fetch.onFetch = { @MainActor in
            c.requestDeselectFromList()
            await c.deselectTask?.value
        }

        await c.select(.thread("t1"))

        XCTAssertNil(c.selectedTarget)
        XCTAssertTrue(c.reading.messages.isEmpty,
                      "a stale in-flight open repopulated the pane for a deselected thread")
    }

    func testMoveToInboxAlsoLeavesSpam() async throws {
        // "Move to Inbox" on a spam thread has to actually leave Spam. Adding INBOX alone leaves both
        // labels present and Gmail keeps filing it under Spam — the same silent no-op ⇧⌘J used to be.
        let s = try await inboxStore()
        try await s.upsertLabels([Label(id: "SPAM", name: "SPAM", type: "system")])
        let c = MailboxCoordinator(store: s, flush: FakeFlush())
        await c.start()

        await c.moveToInbox(.thread("t1"))

        let pend = try await s.pendingMutations()
        XCTAssertTrue(pend.contains { $0.addLabelIDs.contains("INBOX") && $0.removeLabelIDs.contains("SPAM") },
                      "Move to Inbox must remove SPAM as well as adding INBOX")
    }

    // MARK: - transient triage status line (founder request, 2026-09-09)

    func testTriageActionSetsStatusMessage() async throws {
        // A triage action moves the thread out of the current list, so it just vanishes. The sidebar
        // footer says what happened, so an accidental hotkey is legible rather than mysterious.
        let s = try await inboxStore()
        let c = MailboxCoordinator(store: s, flush: FakeFlush())
        await c.start()

        await c.archive(.thread("t1"))

        XCTAssertEqual(c.statusMessage, "Archived")
    }

    func testMarkReadOnOpenSetsNoStatusMessage() async throws {
        // Mark-read-on-open goes through the SAME mutate funnel, but it is implicit behavior rather
        // than a user action — emitting a status there would fire the indicator on every thread open.
        let s = try await inboxStore()      // t1 is UNREAD
        let c = MailboxCoordinator(store: s, flush: FakeFlush())
        await c.start()

        await c.select(.thread("t1"))      // marks read via mutate

        XCTAssertNil(c.statusMessage)
    }

    func testStatusMessageClearsAfterInterval() async throws {
        // Asserts ONLY the clear. Also asserting "the message was set" here would race the timer: with
        // a 1ms duration the clear can fire before the assertion runs, because `archive` awaits a flush
        // and two list reloads first. (That flake shipped to main in ffc2419 and was caught by running
        // the suite repeatedly.) The set case is covered by testTriageActionSetsStatusMessage, which
        // uses the real default duration and so cannot race.
        let s = try await inboxStore()
        let c = MailboxCoordinator(store: s, flush: FakeFlush(), statusDuration: .milliseconds(1))
        await c.start()

        await c.archive(.thread("t1"))
        let clear = c.statusClearTask
        XCTAssertNotNil(clear, "archive must schedule a clear — otherwise the nil below is vacuous")
        await clear?.value                  // await the fade rather than sleeping

        XCTAssertNil(c.statusMessage)
    }

    func testSecondActionReplacesStatusMessage() async throws {
        // Rapid actions replace rather than stack, so the line always shows the most recent thing.
        let s = try await inboxStore()
        let c = MailboxCoordinator(store: s, flush: FakeFlush())
        await c.start()

        await c.toggleStar(.thread("t1"))
        XCTAssertEqual(c.statusMessage, "Starred")
        await c.toggleStar(.thread("t1"))
        XCTAssertEqual(c.statusMessage, "Unstarred")
    }

    func testNotSpamRestoresThreadToInbox() async throws {
        // Gmail's "Not spam" does not merely drop the SPAM label — it puts the thread back in the
        // Inbox. Removing SPAM alone would strand it in All Mail with no folder, which reads to the
        // user as the message disappearing. (Founder live-verify 2026-09-09: ⇧⌘J in Spam was a no-op.)
        let s = try MailStore()
        try await s.upsertLabels([Label(id: "INBOX", name: "INBOX", type: "system"),
                                  Label(id: "SPAM", name: "SPAM", type: "system")])
        try await s.upsertThreads([Thread(id: "t1")])
        try await s.upsertMessages([Message(id: "m1", threadId: "t1", sender: "a@b.com",
                                            subject: "S", internalDate: Date(timeIntervalSince1970: 1))])
        try await s.upsertMessageLabels([MessageLabel(messageId: "m1", labelId: "SPAM")])
        let c = MailboxCoordinator(store: s, flush: FakeFlush())
        await c.start()

        await c.notSpam(.thread("t1"))

        let pend = try await s.pendingMutations()
        XCTAssertTrue(pend.contains { $0.addLabelIDs.contains("INBOX") && $0.removeLabelIDs.contains("SPAM") },
                      "Not spam must add INBOX and remove SPAM, not just remove SPAM")
    }

    /// Stands in for `MutationFlusher` meeting a permanent Gmail rejection: revert the optimistic
    /// local change, drop the queue entry, and report what was undone (GRE-415). The mapping from
    /// `operation` to `Kind` mirrors both the flusher's own dispatch and `LiveFlush`'s translation
    /// across the seam.
    struct RevertingFlush: MutationFlushing {
        let store: MailStore
        func flush() async -> FlushOutcome {
            var reverted: [RevertedChange] = []
            for m in (try? await store.pendingMutations()) ?? [] {
                try? await store.revertLabelChange(messageID: m.messageId, add: m.addLabelIDs, remove: m.removeLabelIDs)
                try? await store.deleteMutation(id: m.id)
                let kind: RevertedChange.Kind = switch m.operation {
                case "trash": .trash
                case "untrash": .untrash
                default: .labels
                }
                reverted.append(RevertedChange(kind: kind, added: m.addLabelIDs, removed: m.removeLabelIDs))
            }
            return FlushOutcome(reverted: reverted)
        }
    }

    func testFlushRevertReappearsInList() async throws {
        let s = try await inboxStore()
        let c = MailboxCoordinator(store: s, flush: RevertingFlush(store: s))
        await c.start()
        XCTAssertEqual(c.list.rows.count, 1)
        await c.archive(.thread("t1"))
        // The optimistic archive removed the thread from the Inbox list, but the flush
        // "reverts" it (simulating a permanent Gmail rejection, exactly as MutationFlusher does),
        // and the coordinator's post-flush reload surfaces the revert -> the thread reappears.
        XCTAssertEqual(c.list.rows.count, 1)
    }

    // MARK: - a reverted change tells the user (GRE-415)

    /// Before this, the thread reappearing above was the WHOLE of the user's notice: an action they
    /// took undoing itself a second later, indistinguishable from a glitch, which is the same reason
    /// the success line exists at all.
    func testARejectedActionReplacesTheSuccessLineWithWhatWasUndone() async throws {
        let s = try await inboxStore()
        let c = MailboxCoordinator(store: s, flush: RevertingFlush(store: s))
        await c.start()

        await c.archive(.thread("t1"))

        XCTAssertEqual(c.statusMessage, "Couldn't archive. Undone.",
                       "the optimistic \"Archived\" is no longer true and must not be what is left up")
    }

    /// The queue OPERATION has to survive the whole trip, not just the labels.
    ///
    /// Put Back rather than Trash deliberately. A trashed entry is `add TRASH, remove INBOX`, which
    /// the label rules would read as a move to TRASH, and the sidebar resolves that id to "Trash", so
    /// the sentence comes out identical either way and the test could not fail. A put-back is
    /// `add INBOX, remove TRASH`, which those same rules would call a move to the Inbox.
    func testARejectedPutBackIsNamedAsAPutBack() async throws {
        let s = try await inboxStore()
        try await s.upsertLabels([Label(id: "TRASH", name: "Trash", type: "system")])
        try await s.upsertMessageLabels([MessageLabel(messageId: "m1", labelId: "TRASH")])
        let c = MailboxCoordinator(store: s, flush: RevertingFlush(store: s))
        await c.start()

        await c.untrash(.thread("t1"))

        XCTAssertEqual(c.statusMessage, "Couldn't move back. Undone.")
    }

    /// A category tab is a label id, and `SidebarItem` does not model it as one, so the sidebar
    /// lookup cannot find it. Without the category fallback in `labelName` this reads
    /// "Couldn't move to CATEGORY_SOCIAL. Undone."
    func testARejectedRecategorizeNamesTheCategoryNotItsLabelID() async throws {
        let s = try await inboxStore()
        try await s.upsertLabels([Label(id: "CATEGORY_SOCIAL", name: "CATEGORY_SOCIAL", type: "system")])
        let c = MailboxCoordinator(store: s, flush: RevertingFlush(store: s))
        await c.start()

        await c.recategorize(.thread("t1"), to: .social)

        XCTAssertEqual(c.statusMessage, "Couldn't move to Social. Undone.")
    }

    /// Mark-read-on-open is deliberately silent when it works (it passes a nil status, since the user
    /// never asked for it), and deliberately NOT silent when it is undone: they can see the row go
    /// bold again, and an unexplained change is what this exists to prevent.
    func testAnImplicitMarkReadSpeaksWhenItIsRejected() async throws {
        let s = try await inboxStore()   // m1 is unread
        let c = MailboxCoordinator(store: s, flush: RevertingFlush(store: s))
        await c.start()

        await c.select(.thread("t1"))    // marks read via mutate, with no status of its own

        XCTAssertEqual(c.statusMessage, "Couldn't mark read. Undone.")
    }

    /// A flush that rejects nothing must leave the confirmation alone. Without the empty-batch nil
    /// this is where every successful action would lose its status line.
    func testASuccessfulFlushLeavesTheConfirmationOnScreen() async throws {
        let s = try await inboxStore()
        let c = MailboxCoordinator(store: s, flush: FakeFlush())
        await c.start()

        await c.archive(.thread("t1"))

        XCTAssertEqual(c.statusMessage, "Archived")
    }

    /// A reverted change gets longer than an ordinary confirmation: it is the only account the user
    /// will get of why the thread came back, and GRE-414 already recorded 1.2s as too short to react
    /// to. Both durations are injected, so this asserts the CHOICE and not a wall clock.
    func testARevertedChangeStaysUpLongerThanAConfirmation() async throws {
        let s = try await inboxStore()
        let c = MailboxCoordinator(store: s, flush: RevertingFlush(store: s),
                                   statusDuration: .milliseconds(1),
                                   revertStatusDuration: .seconds(30))
        await c.start()

        await c.archive(.thread("t1"))
        // Long past the ordinary duration. Using the revert duration here would have blanked it.
        try await Task.sleep(for: .milliseconds(50))

        XCTAssertEqual(c.statusMessage, "Couldn't archive. Undone.")
    }

    // MARK: - mark-read-on-open writes only unread messages (GRE-448 §7.4)

    func testOpeningAThreadQueuesMarkReadOnlyForItsUnreadMessages() async throws {
        // Fails with the pre-§7.4 `mutate(target, remove: UNREAD)`, whose thread arm queues m2 too.
        let s = try await inboxStore()   // m1: Inbox, unread
        try await s.upsertMessages([
            Message(id: "m2", threadId: "t1", sender: "c@d.com", subject: "S",
                    internalDate: Date(timeIntervalSince1970: 2)),
            Message(id: "m3", threadId: "t1", sender: "e@f.com", subject: "S",
                    internalDate: Date(timeIntervalSince1970: 3)),
        ])
        try await s.upsertMessageLabels([MessageLabel(messageId: "m2", labelId: "INBOX"),   // read
                                         MessageLabel(messageId: "m3", labelId: "INBOX"),
                                         MessageLabel(messageId: "m3", labelId: "UNREAD")])
        let c = MailboxCoordinator(store: s, flush: FakeFlush())
        await c.start()

        await c.select(.thread("t1"))

        let pend = try await s.pendingMutations()
        XCTAssertEqual(Set(pend.map(\.messageId)), ["m1", "m3"], "m2 was already read, so nothing is queued for it")
        XCTAssertEqual(pend.count, 2)
        XCTAssertTrue(pend.allSatisfy { $0.addLabelIDs.isEmpty && $0.removeLabelIDs == ["UNREAD"] })
        let stillUnread = try await s.messageIDs(inThread: "t1", withLabel: "UNREAD")
        XCTAssertTrue(stillUnread.isEmpty)
        XCTAssertFalse(try XCTUnwrap(c.list.rows.first).isUnread)
    }

    func testOpeningAMessageMarksOnlyThatMessageRead() async throws {
        // A guard, not a driver: it already passes, because Task 7's `mutate` touches one message for a
        // message target. It stops the rewrite below from widening the message arm to its thread.
        let s = try await inboxStore()   // m1: Inbox, unread
        try await s.upsertMessages([Message(id: "m2", threadId: "t1", sender: "c@d.com", subject: "S",
                                            internalDate: Date(timeIntervalSince1970: 2))])
        try await s.upsertMessageLabels([MessageLabel(messageId: "m2", labelId: "INBOX"),
                                         MessageLabel(messageId: "m2", labelId: "UNREAD")])
        let c = MailboxCoordinator(store: s, flush: FakeFlush())
        await c.start()
        // Message rows arrive with message mode (Task 9); inject the unread row the click would come from.
        c.list.setRows([MailRow(id: .message("m2"), threadID: "t1",
                                participants: [Person(name: "c@d.com", address: "c@d.com")], subject: "S",
                                snippet: "", date: "", isUnread: true, isStarred: false, isInInbox: true,
                                chips: [], messageCount: 1)])

        await c.select(.message("m2"))

        let pend = try await s.pendingMutations()
        XCTAssertEqual(pend.map(\.messageId), ["m2"])
        XCTAssertEqual(pend.first?.removeLabelIDs, ["UNREAD"])
        let m1 = try await s.labelIDs(forMessage: "m1")
        XCTAssertTrue(m1.contains("UNREAD"), "the sibling stays unread")
    }

    // MARK: - queued changes are sent without another action (review 1-sync-store #1)

    /// What a sync does, in order, so a test can see the queue drained BEFORE the delta reads Gmail.
    actor SyncStepLog {
        private(set) var steps: [String] = []
        func add(_ step: String) { steps.append(step) }
    }
    struct LoggingFlush: MutationFlushing {
        let log: SyncStepLog
        func flush() async -> FlushOutcome { await log.add("flush"); return FlushOutcome() }
    }
    struct LoggingSync: MailSyncing {
        let log: SyncStepLog
        func initialSync(accounts: [String], onProgress: (@Sendable (Int, Int) -> Void)?) async -> [AccountSyncFailure] { [] }
        func delta() async -> [AccountSyncFailure] { await log.add("delta"); return [] }
        func reconcileLabels() async -> [AccountSyncFailure] { [] }
    }

    /// An archive made offline stays queued after its own flush fails. Before, only the NEXT triage
    /// action flushed again: every sync tick, launch, wake and Reset Local Copy's own sync drained the
    /// Outbox and ran the delta, and left the archive off Gmail for as long as the user did nothing.
    /// The tick (which launch and wake also run) now sends it, before the delta reads Gmail.
    func testASyncSendsQueuedChangesBeforeItsDelta() async throws {
        let s = try await inboxStore()
        let log = SyncStepLog()
        let c = MailboxCoordinator(store: s, flush: LoggingFlush(log: log), sync: LoggingSync(log: log))
        await c.start()

        await c.syncNow(reconcilingLabels: false)

        let steps = await log.steps
        XCTAssertEqual(steps, ["flush", "delta"], "the sync left the queue for the next triage action")
    }

    /// A change Gmail refuses on a sync's flush is reverted like one refused right after the action,
    /// and the user is told the same way: the row coming back with nothing said reads as a glitch.
    func testAChangeRefusedOnASyncSaysWhatWasUndone() async throws {
        let s = try await inboxStore()
        let c = MailboxCoordinator(store: s, flush: NoFlush())
        await c.start()
        await c.archive(.thread("t1"))                          // queued; its own flush sent nothing
        let refusing = MailboxCoordinator(store: s, flush: RevertingFlush(store: s))
        await refusing.start()

        await refusing.syncNow(reconcilingLabels: false)

        XCTAssertEqual(refusing.statusMessage, "Couldn't archive. Undone.")
        XCTAssertEqual(refusing.list.rows.count, 1, "the reverted archive is back in the Inbox")
    }
}
