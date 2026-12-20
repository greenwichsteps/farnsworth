import XCTest
@testable import FarnsworthUI
import MailStore

/// Selecting more than one row (GRE-194).
@MainActor
final class MultiSelectionTests: XCTestCase {
    private func inboxStore(threads: Int) async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertLabels([Label(id: "INBOX", name: "INBOX", type: "system"),
                                  Label(id: "UNREAD", name: "UNREAD", type: "system"),
                                  Label(id: "STARRED", name: "STARRED", type: "system")])
        for i in 1...threads {
            try await s.upsertThreads([Thread(id: "t\(i)")])
            try await s.upsertMessages([Message(id: "m\(i)", threadId: "t\(i)", sender: "a@b.com",
                                                subject: "S\(i)",
                                                internalDate: Date(timeIntervalSince1970: TimeInterval(i)))])
            try await s.upsertMessageLabels([MessageLabel(messageId: "m\(i)", labelId: "INBOX")])
        }
        return s
    }

    private func coordinator(_ threads: Int = 3) async throws -> MailboxCoordinator {
        let c = MailboxCoordinator(store: try await inboxStore(threads: threads))
        await c.start()
        return c
    }

    func testSelectingSeveralRowsKeepsThemAllSelected() async throws {
        let c = try await coordinator()
        c.selectFromList([.thread("t1"), .thread("t2"), .thread("t3")])
        XCTAssertEqual(c.selectedTargets, [.thread("t1"), .thread("t2"), .thread("t3")])
    }

    /// The load-bearing one. Everything that reads `selectedTarget` wants "the row this acts on", and
    /// with three selected there is no such row. Returning any of them would let a toolbar button act
    /// on one row of three while the user watched three stay highlighted.
    func testThereIsNoSingleTargetWhileSeveralAreSelected() async throws {
        let c = try await coordinator()
        c.selectFromList([.thread("t1"), .thread("t2")])
        XCTAssertNil(c.selectedTarget)
    }

    func testOneSelectedRowIsStillTheSingleTarget() async throws {
        let c = try await coordinator()
        c.selectFromList([.thread("t2")])
        XCTAssertEqual(c.selectedTarget, .thread("t2"))
    }

    func testNarrowingBackToOneRestoresTheSingleTarget() async throws {
        let c = try await coordinator()
        c.selectFromList([.thread("t1"), .thread("t2")])
        c.selectFromList([.thread("t2")])
        XCTAssertEqual(c.selectedTarget, .thread("t2"))
    }

    /// There is no conversation to show, so leaving the previous one rendered behind a toolbar that now
    /// means something else is the GRE-380 shape: what is on screen must not disagree with what an
    /// action would touch.
    func testSelectingSeveralClearsTheConversationOnScreen() async throws {
        let c = try await coordinator()
        await c.select(.thread("t1"))
        XCTAssertFalse(c.reading.messages.isEmpty, "the fixture never opened a conversation")

        c.selectFromList([.thread("t1"), .thread("t2")])

        XCTAssertTrue(c.reading.messages.isEmpty)
        XCTAssertNil(c.reading.target)
    }

    func testSelectingOneRowDoesNotClearThePaneItIsAboutToFill() async throws {
        let c = try await coordinator()
        await c.select(.thread("t1"))
        c.selectFromList([.thread("t1")])
        XCTAssertFalse(c.reading.messages.isEmpty,
                       "re-selecting the open conversation blanked it")
    }

    /// A row the user never selected must not be dragged in by an action on the others.
    func testAnUnselectedRowStaysOut() async throws {
        let c = try await coordinator()
        c.selectFromList([.thread("t1"), .thread("t3")])
        XCTAssertFalse(c.selectedTargets.contains(.thread("t2")))
    }
}

/// What a triage action means over several rows at once (GRE-194).
final class BulkTriageRuleTests: XCTestCase {
    private func row(_ id: String, unread: Bool = false, starred: Bool = false,
                     inTrash: Bool = false, inSpam: Bool = false) -> MailRow {
        MailRow(id: .thread(id), threadID: id, participants: [], subject: "S", snippet: "",
                date: "", isUnread: unread, isStarred: starred, isInInbox: true, chips: [],
                messageCount: 1, isInSpam: inSpam, isInTrash: inTrash)
    }

    /// Gmail's and Apple Mail's rule: the offered action is the one with something to do. Press it
    /// over three read rows and one unread and all four end up READ, which is what the button said.
    func testOneUnreadRowMakesTheWholeSelectionReadable() {
        XCTAssertTrue(BulkTriage.marksRead([row("a"), row("b"), row("c", unread: true)]))
    }

    func testAnAlreadyReadSelectionOffersToMakeItUnread() {
        XCTAssertFalse(BulkTriage.marksRead([row("a"), row("b")]))
    }

    func testOneUnstarredRowMakesTheWholeSelectionStarrable() {
        XCTAssertTrue(BulkTriage.stars([row("a", starred: true), row("b")]))
    }

    func testAnAlreadyStarredSelectionOffersToUnstarIt() {
        XCTAssertFalse(BulkTriage.stars([row("a", starred: true), row("b", starred: true)]))
    }

    func testOneRowOutsideTheTrashMakesTheWholeSelectionTrashable() {
        XCTAssertTrue(BulkTriage.trashes([row("a", inTrash: true), row("b")]))
    }

    func testAnAllTrashedSelectionOffersToPutItBack() {
        XCTAssertFalse(BulkTriage.trashes([row("a", inTrash: true), row("b", inTrash: true)]))
    }

    func testOneRowOutsideSpamMakesTheWholeSelectionReportable() {
        XCTAssertTrue(BulkTriage.reportsSpam([row("a", inSpam: true), row("b")]))
    }

    /// An empty selection has nothing to do in either direction. The callers all guard on it; this
    /// pins that neither rule invents work from nothing.
    func testAnEmptySelectionAsksForNothing() {
        XCTAssertFalse(BulkTriage.marksRead([]))
        XCTAssertFalse(BulkTriage.stars([]))
        XCTAssertFalse(BulkTriage.trashes([]))
        XCTAssertFalse(BulkTriage.reportsSpam([]))
    }

    /// The common case keeps the wording it has had since 2026-09-09. A bulk feature is no reason to
    /// reword the line the user sees ninety-nine times out of a hundred.
    func testOneRowKeepsTheSingularStatusLine() {
        XCTAssertEqual(BulkTriage.status("Archived", count: 1, mode: .conversations), "Archived")
    }

    func testSeveralRowsSayHowMany() {
        XCTAssertEqual(BulkTriage.status("Archived", count: 4, mode: .conversations),
                       "Archived 4 conversations")
    }

    /// With threading off the rows ARE messages, and calling four of them conversations is false.
    func testTheUnitFollowsTheListMode() {
        XCTAssertEqual(BulkTriage.status("Archived", count: 4, mode: .messages),
                       "Archived 4 messages")
    }

    /// The count goes after the verb, before the rest (founder, 2026-11-04: "Marked unread 4 messages"
    /// read wrong); one row reads as it always has.
    func testTheCountComesAfterTheVerb() {
        XCTAssertEqual(BulkTriage.status("Marked", "unread", count: 4, mode: .messages), "Marked 4 messages unread")
        XCTAssertEqual(BulkTriage.status("Moved", "to Trash", count: 5, mode: .conversations),
                       "Moved 5 conversations to Trash")
        XCTAssertEqual(BulkTriage.status("Marked", "unread", count: 1, mode: .messages), "Marked unread")
    }
}

/// Acting on several rows at once (GRE-194).
@MainActor
final class BulkActionTests: XCTestCase {
    actor CountingFlush: MutationFlushing {
        private(set) var flushes = 0
        func flush() async -> FlushOutcome { flushes += 1; return FlushOutcome() }
    }

    /// A thread with SEVERAL messages, which is the only fixture that can tell a thread-level star
    /// (one label, newest message) from a per-message sweep (N labels). The single-message fixture
    /// below cannot, and that is exactly why a regression to the sweep passed the whole suite.
    private func twoMessageThreadStore() async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertLabels([Label(id: "INBOX", name: "Inbox", type: "system"),
                                  Label(id: "STARRED", name: "STARRED", type: "system")])
        try await s.upsertThreads([Thread(id: "t1")])
        try await s.upsertMessages([
            Message(id: "m1", threadId: "t1", sender: "a@b.com", subject: "S",
                    internalDate: Date(timeIntervalSince1970: 1)),
            Message(id: "m2", threadId: "t1", sender: "c@d.com", subject: "S",
                    internalDate: Date(timeIntervalSince1970: 2)),
        ])
        try await s.upsertMessageLabels([MessageLabel(messageId: "m1", labelId: "INBOX"),
                                         MessageLabel(messageId: "m2", labelId: "INBOX")])
        return s
    }

    private func starredMessageIDs(_ s: MailStore) async throws -> [String] {
        try await s.messages(withLabel: "STARRED").map(\.id).sorted()
    }

    private func store(threads: Int, unread: Bool = false) async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertLabels([Label(id: "INBOX", name: "Inbox", type: "system"),
                                  Label(id: "UNREAD", name: "UNREAD", type: "system"),
                                  Label(id: "STARRED", name: "STARRED", type: "system"),
                                  Label(id: "TRASH", name: "Trash", type: "system")])
        for i in 1...threads {
            try await s.upsertThreads([Thread(id: "t\(i)")])
            try await s.upsertMessages([Message(id: "m\(i)", threadId: "t\(i)", sender: "a@b.com",
                                                subject: "S\(i)",
                                                internalDate: Date(timeIntervalSince1970: TimeInterval(i)))])
            var labels = [MessageLabel(messageId: "m\(i)", labelId: "INBOX")]
            if unread { labels.append(MessageLabel(messageId: "m\(i)", labelId: "UNREAD")) }
            try await s.upsertMessageLabels(labels)
        }
        return s
    }

    func testArchivingSeveralRowsTakesThemAllOutOfTheInbox() async throws {
        let s = try await store(threads: 3)
        let c = MailboxCoordinator(store: s)
        await c.start()
        c.selectFromList([.thread("t1"), .thread("t3")])

        await c.archiveSelection()

        let remaining = Set(c.list.rows.map(\.id))
        XCTAssertEqual(remaining, [.thread("t2")], "the wrong rows left the Inbox")
    }

    /// The reason the batch is one pass rather than a loop. Thirty rows must not be thirty serialized
    /// round trips to Gmail with the list rebuilt between each.
    func testABulkActionCostsONEFlushHoweverManyRowsItTouches() async throws {
        let s = try await store(threads: 4)
        let flush = CountingFlush()
        let c = MailboxCoordinator(store: s, flush: flush)
        await c.start()
        c.selectFromList([.thread("t1"), .thread("t2"), .thread("t3"), .thread("t4")])

        await c.archiveSelection()

        let flushes = await flush.flushes
        XCTAssertEqual(flushes, 1)
    }

    /// `pendingUndo` is ONE slot, so a loop would leave ⌘Z undoing only the last row. It works because
    /// the undo already carried a LIST of per-message inverses (GRE-414); a batch is a longer list.
    func testUndoReversesTheWholeBatchNotJustItsLastRow() async throws {
        let s = try await store(threads: 3)
        let c = MailboxCoordinator(store: s)
        await c.start()
        c.selectFromList([.thread("t1"), .thread("t2"), .thread("t3")])
        await c.archiveSelection()
        XCTAssertTrue(c.list.rows.isEmpty)

        await c.undo()

        XCTAssertEqual(Set(c.list.rows.map(\.id)),
                       [.thread("t1"), .thread("t2"), .thread("t3")])
    }

    func testTheStatusLineSaysHowManyRowsMoved() async throws {
        let s = try await store(threads: 3)
        let c = MailboxCoordinator(store: s)
        await c.start()
        c.selectFromList([.thread("t1"), .thread("t2")])

        await c.archiveSelection()

        XCTAssertEqual(c.statusMessage, "Archived 2 conversations")
    }

    /// A bulk mark-read is ABSOLUTE. Per-row toggling over a mixed selection would mark the read ones
    /// unread, which is the opposite of what the button says for half the rows.
    func testMarkingAMixedSelectionReadReadsAllOfIt() async throws {
        let s = try await store(threads: 2, unread: true)
        // One of them is already read, so a toggle would flip it the wrong way.
        try await s.applyLabelChange(messageID: "m1", add: [], remove: ["UNREAD"])
        let c = MailboxCoordinator(store: s)
        await c.start()
        c.selectFromList([.thread("t1"), .thread("t2")])

        await c.markSelection(read: true)

        XCTAssertEqual(c.list.rows.filter(\.isUnread).count, 0,
                       "a row came back unread from an action that said Mark as Read")
    }

    func testStarringAMixedSelectionStarsAllOfIt() async throws {
        let s = try await store(threads: 2)
        try await s.applyLabelChange(messageID: "m1", add: ["STARRED"], remove: [])
        let c = MailboxCoordinator(store: s)
        await c.start()
        c.selectFromList([.thread("t1"), .thread("t2")])

        await c.setSelectionStarred(true)

        XCTAssertEqual(c.list.rows.filter(\.isStarred).count, 2)
    }

    /// Gmail's thread star is a UNION over the conversation's messages (GRE-427, verified live), so
    /// starring a conversation writes ONE label, to its newest message. Writing one per message is
    /// GRE-434, the two thread-star routes disagreeing: the conversation view then draws a filled
    /// star on every message, and it costs N `messages.modify` instead of one.
    ///
    /// This needs a thread with TWO messages. The first version of the star tests used a fixture
    /// giving every thread one message, where the two writes are identical, so the regression that
    /// shipped in this branch's second commit passed the entire suite (review I3, T2).
    func testStarringAConversationWritesOneLabelAndNotOnePerMessage() async throws {
        let s = try await twoMessageThreadStore()
        let c = MailboxCoordinator(store: s)
        await c.start()
        c.selectFromList([.thread("t1")])

        await c.setSelectionStarred(true)

        let starred = try await starredMessageIDs(s)
        XCTAssertEqual(starred, ["m2"], "the star was written to every message of the conversation")
    }

    /// And the asymmetry that goes with it: one survivor keeps the conversation starred, so UNSTAR
    /// has to sweep every message. The same fixture is what makes this provable.
    func testUnstarringAConversationSweepsEveryMessage() async throws {
        let s = try await twoMessageThreadStore()
        try await s.applyLabelChange(messageID: "m1", add: ["STARRED"], remove: [])
        try await s.applyLabelChange(messageID: "m2", add: ["STARRED"], remove: [])
        let c = MailboxCoordinator(store: s)
        await c.start()
        c.selectFromList([.thread("t1")])

        await c.setSelectionStarred(false)

        let starred = try await starredMessageIDs(s)
        XCTAssertEqual(starred, [], "a starred message survived the unstar and keeps the thread starred")
    }

    /// Starring something already starred must not write a second label.
    func testStarringAnAlreadyStarredConversationWritesNothing() async throws {
        let s = try await twoMessageThreadStore()
        let c = MailboxCoordinator(store: s)
        await c.start()
        c.selectFromList([.thread("t1")])
        await c.setSelectionStarred(true)

        await c.setSelectionStarred(true)

        let starred = try await starredMessageIDs(s)
        XCTAssertEqual(starred, ["m2"])
    }

    /// Unstarring has to sweep every message, not only the newest: Gmail's thread star is a UNION, so
    /// one survivor keeps the conversation starred while the button claims it is not (GRE-427).
    func testUnstarringASelectionActuallyUnstarsIt() async throws {
        let s = try await store(threads: 2)
        let c = MailboxCoordinator(store: s)
        await c.start()
        c.selectFromList([.thread("t1"), .thread("t2")])
        await c.setSelectionStarred(true)

        await c.setSelectionStarred(false)

        XCTAssertEqual(c.list.rows.filter(\.isStarred).count, 0)
    }

    func testABulkActionDeselectsEverythingItActedOn() async throws {
        let s = try await store(threads: 3)
        let c = MailboxCoordinator(store: s)
        await c.start()
        c.selectFromList([.thread("t1"), .thread("t2")])
        await c.archiveSelection()
        await c.openSuccessorTask?.value
        XCTAssertTrue(c.selectedTargets.isDisjoint(with: [.thread("t1"), .thread("t2")]))
        XCTAssertEqual(c.selectedTargets, [.thread("t3")], "and the row left over opens (next after archive)")
    }

    /// And deselects ONLY what it acted on. The case that distinguishes the two is a SINGLE-row action
    /// dispatched while several rows are selected — a right-click OUTSIDE the selection, or any
    /// surface acting on one row while others are selected. Clearing the lot there would throw away a
    /// selection the user built by hand.
    func testASingleRowActionLeavesTheRestOfTheSelectionAlone() async throws {
        let s = try await store(threads: 3)
        let c = MailboxCoordinator(store: s)
        await c.start()
        c.selectFromList([.thread("t1"), .thread("t2"), .thread("t3")])

        await c.trash(.thread("t1"))

        XCTAssertEqual(c.selectedTargets, [.thread("t2"), .thread("t3")])
    }

    func testAnEmptySelectionDoesNothingAtAll() async throws {
        let s = try await store(threads: 2)
        let flush = CountingFlush()
        let c = MailboxCoordinator(store: s, flush: flush)
        await c.start()
        c.selectFromList([])

        await c.archiveSelection()
        await c.markSelection(read: true)
        await c.setSelectionStarred(true)
        await c.perform(TrashAction.trash)

        let flushes = await flush.flushes
        XCTAssertEqual(flushes, 0, "an empty selection reached Gmail")
        XCTAssertEqual(c.list.rows.count, 2)
    }

    /// A selected target with no row is KEPT, and that is deliberate.
    ///
    /// `MailboxActionAvailability` is explicit that a target and a row are different questions: a
    /// thread selected in search results, or one that has just left the current mailbox, has a target
    /// and no row, and triage must still work on it. Dropping those would make a bulk action a silent
    /// no-op on exactly the rows the user could see when they pressed it. They sort last, because
    /// there is no list position to put them in.
    func testASelectedTargetWithNoRowIsStillActedOn() async throws {
        let s = try await store(threads: 2)
        let c = MailboxCoordinator(store: s)
        await c.start()
        c.selectFromList([.thread("t1"), .thread("t999")])

        XCTAssertEqual(c.orderedSelection, [.thread("t1"), .thread("t999")])
    }

    /// The order comes from the list, not from the Set, so a batch writes and reports the same way
    /// every time.
    ///
    /// Eight rows rather than three on purpose. This is the one assertion here that a `Set` could
    /// satisfy by accident, since its iteration order is by hash and nothing stops that coinciding
    /// with the list's; at three rows it would agree one time in six, which is a test that passes by
    /// luck. At eight it is one in forty thousand.
    func testTheSelectionIsOrderedAsTheListShowsIt() async throws {
        let s = try await store(threads: 8)
        let c = MailboxCoordinator(store: s)
        await c.start()
        let listed = c.list.rows.map(\.id)
        c.selectFromList(Set(listed))

        XCTAssertEqual(c.orderedSelection, listed)
    }
}

/// "Move to" over several rows (GRE-194). It exists because the alternative was a dead menu: the
/// entry is offered whenever triage is, and a target-less dispatch returned early in silence.
@MainActor
final class BulkMoveTests: XCTestCase {
    private func store() async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertLabels([Label(id: "INBOX", name: "Inbox", type: "system"),
                                  Label(id: "SPAM", name: "Spam", type: "system"),
                                  Label(id: "TRASH", name: "Trash", type: "system"),
                                  Label(id: "L1", name: "Work", type: "user")])
        for i in 1...3 {
            try await s.upsertThreads([Thread(id: "t\(i)")])
            try await s.upsertMessages([Message(id: "m\(i)", threadId: "t\(i)", sender: "a@b.com",
                                                subject: "S", internalDate: Date(timeIntervalSince1970: TimeInterval(i)))])
            try await s.upsertMessageLabels([MessageLabel(messageId: "m\(i)", labelId: "INBOX")])
        }
        return s
    }

    func testMovingASelectionToALabelMovesEveryRow() async throws {
        let c = MailboxCoordinator(store: try await store())
        await c.start()
        c.selectFromList([.thread("t1"), .thread("t2")])

        await MoveDestinations.run(MoveDestination(name: "Work", icon: "tag", action: .label(UserLabel(account: Account.migratedID, labelID: "L1", name: "L"))),
                                   onSelectionOf: c)

        // Both left the Inbox; the untouched one stayed.
        XCTAssertEqual(c.list.rows.map(\.id), [.thread("t3")])
    }

    func testMovingASelectionToTheTrashTrashesEveryRow() async throws {
        let c = MailboxCoordinator(store: try await store())
        await c.start()
        c.selectFromList([.thread("t1"), .thread("t2")])

        await MoveDestinations.run(MoveDestination(name: "Trash", icon: "trash", action: .trash),
                                   onSelectionOf: c)

        XCTAssertEqual(c.list.rows.map(\.id), [.thread("t3")])
    }

    /// The whole point: an entry that is offered must actually do something.
    func testEveryDestinationReachesTheStore() async throws {
        let destinations: [MoveDestination] = [
            MoveDestination(name: "Work", icon: "tag", action: .label(UserLabel(account: Account.migratedID, labelID: "L1", name: "L"))),
            MoveDestination(name: "Inbox", icon: "tray", action: .inbox),
            MoveDestination(name: "Trash", icon: "trash", action: .trash),
            MoveDestination(name: "Spam", icon: "exclamationmark.octagon", action: .spam(.report)),
        ]
        for destination in destinations {
            let c = MailboxCoordinator(store: try await store())
            await c.start()
            c.selectFromList([.thread("t1"), .thread("t2")])

            await MoveDestinations.run(destination, onSelectionOf: c)

            XCTAssertNotNil(c.statusMessage,
                            "\(destination.name) was offered over a selection and did nothing")
        }
    }

    /// GRE-523: the list's right-click menu names its own targets, which are NOT the selection when the
    /// click lands outside it. Every destination must move exactly those rows and leave the selected
    /// ones where they are. The fixture forces the branch: the selection and the target are disjoint,
    /// so a dispatch that fell back to the selection moves the wrong rows and keeps the right one.
    func testMovingExplicitTargetsMovesThemAndNotTheSelection() async throws {
        let destinations: [MoveDestination] = [
            MoveDestination(name: "Work", icon: "tag", action: .label(UserLabel(account: Account.migratedID, labelID: "L1", name: "L"))),
            MoveDestination(name: "Trash", icon: "trash", action: .trash),
            MoveDestination(name: "Spam", icon: "exclamationmark.octagon", action: .spam(.report)),
        ]
        for destination in destinations {
            let c = MailboxCoordinator(store: try await store())
            await c.start()
            c.selectFromList([.thread("t1"), .thread("t2")])

            await MoveDestinations.run(destination, on: [.thread("t3")], coordinator: c)

            XCTAssertEqual(c.list.rows.map(\.id), [.thread("t2"), .thread("t1")],
                           "\(destination.name) moved something other than the row it was asked to")
        }
    }
}

/// The three defects a whole-branch review found in the first cut of the bulk path (GRE-194).
@MainActor
final class BulkSelectionHazardTests: XCTestCase {
    actor CountingFlush: MutationFlushing {
        private(set) var flushes = 0
        func flush() async -> FlushOutcome { flushes += 1; return FlushOutcome() }
    }

    private func store(threads: Int, starred: Bool = false) async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertLabels([Label(id: "INBOX", name: "Inbox", type: "system"),
                                  Label(id: "STARRED", name: "Starred", type: "system"),
                                  Label(id: "SPAM", name: "Spam", type: "system"),
                                  Label(id: "UNREAD", name: "UNREAD", type: "system")])
        for i in 1...threads {
            try await s.upsertThreads([Thread(id: "t\(i)")])
            try await s.upsertMessages([Message(id: "m\(i)", threadId: "t\(i)", sender: "a@b.com",
                                                subject: "S",
                                                internalDate: Date(timeIntervalSince1970: TimeInterval(i)))])
            var labels = [MessageLabel(messageId: "m\(i)", labelId: "INBOX")]
            if starred { labels.append(MessageLabel(messageId: "m\(i)", labelId: "STARRED")) }
            try await s.upsertMessageLabels(labels)
        }
        return s
    }

    /// Reporting spam was the one bulk verb that looped the single-row version, so `pendingUndo` — one
    /// slot — was overwritten on each pass. ⌘Z after reporting three conversations brought back ONE
    /// and left two in Spam, while the status line and the Edit menu both claimed otherwise. Gmail
    /// empties Spam after thirty days, so that is a recoverable-window hazard (review I1).
    func testUndoAfterABulkSpamReportBringsBackEveryConversation() async throws {
        let s = try await store(threads: 3)
        let c = MailboxCoordinator(store: s)
        await c.start()
        c.selectFromList([.thread("t1"), .thread("t2"), .thread("t3")])
        await c.perform(SpamAction.report)
        XCTAssertTrue(c.list.rows.isEmpty, "the fixture did not leave the Inbox")

        await c.undo()

        XCTAssertEqual(Set(c.list.rows.map(\.id)),
                       [.thread("t1"), .thread("t2"), .thread("t3")])
    }

    /// And it cost one serialized Gmail flush per row, which is the cost model the batch exists for.
    func testABulkSpamReportCostsOneFlush() async throws {
        let s = try await store(threads: 3)
        let flush = CountingFlush()
        let c = MailboxCoordinator(store: s, flush: flush)
        await c.start()
        c.selectFromList([.thread("t1"), .thread("t2"), .thread("t3")])

        await c.perform(SpamAction.report)

        let flushes = await flush.flushes
        XCTAssertEqual(flushes, 1)
    }

    func testABulkSpamReportSaysHowManyItReported() async throws {
        let s = try await store(threads: 2)
        let c = MailboxCoordinator(store: s)
        await c.start()
        c.selectFromList([.thread("t1"), .thread("t2")])

        await c.perform(SpamAction.report)

        XCTAssertEqual(c.statusMessage, "Reported 2 conversations as spam")
    }

    /// A selection must not outlive its rows.
    ///
    /// Unstarring in the Starred mailbox is the case with no `clearReadingIfSelected`: the rows leave
    /// the list and, before the fix, the app was left holding three selected targets with no rows,
    /// `canTriage` true and `trashAction` defaulting to `.trash` because there were no rows to say
    /// otherwise. One ⌘⌫ then trashed three conversations the user could not see (review I2).
    func testABulkActionThatEmptiesItsOwnRowsLeavesNothingSelected() async throws {
        let s = try await store(threads: 3, starred: true)
        let c = MailboxCoordinator(store: s)
        await c.start()
        await c.select(item: .systemLabel(id: "STARRED", name: "Starred"))
        c.selectFromList([.thread("t1"), .thread("t2"), .thread("t3")])
        XCTAssertEqual(c.list.rows.count, 3, "the fixture is not showing the Starred mailbox")

        await c.setSelectionStarred(false)

        XCTAssertTrue(c.list.rows.isEmpty, "they did not leave the Starred mailbox")
        XCTAssertTrue(c.selectedTargets.isEmpty,
                      "an invisible selection survived, and ⌘⌫ would still act on it")
        XCTAssertTrue(c.reading.messages.isEmpty)
    }

    /// A row that is still listed after an action stays selected: the prune drops what has GONE, not
    /// the selection.
    func testASelectionSurvivesAnActionThatLeavesItsRowsListed() async throws {
        let s = try await store(threads: 3)
        let c = MailboxCoordinator(store: s)
        await c.start()
        c.selectFromList([.thread("t1"), .thread("t2")])

        await c.markSelection(read: false)   // the rows stay in the Inbox

        XCTAssertEqual(c.selectedTargets, [.thread("t1"), .thread("t2")])
    }

    /// A multi-selection cannot be mapped across a mode switch: `selectedTarget` is nil for one, so
    /// every branch of `setListMode` read "nothing selected" and returned, leaving THREAD targets
    /// selected while the list showed messages. ⌘⌫ then trashed whole conversations while the visible
    /// rows were individual messages, and the pane called them messages (review I2, second instance).
    func testSwitchingListModeWithSeveralRowsSelectedClearsTheSelection() async throws {
        let s = try await store(threads: 3)
        let c = MailboxCoordinator(store: s)
        await c.start()
        c.selectFromList([.thread("t1"), .thread("t2")])

        await c.setListMode(.messages)

        XCTAssertTrue(c.selectedTargets.isEmpty,
                      "thread targets survived into message mode, where ⌘⌫ would trash whole threads")
        XCTAssertTrue(c.reading.messages.isEmpty)
    }
}


/// What the list's right-click menu acts on.
///
/// WHICH rows (founder, 2026-09-23: the selection when the click is inside it, that row alone when it
/// is not) is decided by AppKit since GRE-523: `.contextMenu(forSelectionType:)` hands the menu that
/// exact set, and it is checked live, not here. These cover what the app does with the set. The
/// per-row linear-lookup test that used to live here went with the per-row menu itself: the menu is
/// now built once per menu opened, not once per row per list update.
@MainActor
final class ListMenuTargetTests: XCTestCase {
    private func coordinator(_ threads: Int = 4) async throws -> MailboxCoordinator {
        let s = try MailStore()
        // TRASH and STARRED seeded even though the fixture starts with neither: `message_label.labelId`
        // is a NOT NULL FK to `label(id)`, so a write naming a label the store has never seen throws
        // SQLite 19 — and `applyStoreChange` swallows it with `try?`, so the test simply sees nothing
        // happen. That cost a round here.
        try await s.upsertLabels([Label(id: "INBOX", name: "Inbox", type: "system"),
                                  Label(id: "TRASH", name: "Trash", type: "system"),
                                  Label(id: "STARRED", name: "Starred", type: "system")])
        for i in 1...threads {
            try await s.upsertThreads([Thread(id: "t\(i)")])
            try await s.upsertMessages([Message(id: "m\(i)", threadId: "t\(i)", sender: "a@b.com",
                                                subject: "S",
                                                internalDate: Date(timeIntervalSince1970: TimeInterval(i)))])
            try await s.upsertMessageLabels([MessageLabel(messageId: "m\(i)", labelId: "INBOX")])
        }
        let c = MailboxCoordinator(store: s)
        await c.start()
        return c
    }

    /// AppKit hands the menu a SET; every bulk verb and every caption reads it in list order, the order
    /// `orderedSelection` has always had, so a menu action and the same toolbar action agree.
    func testTheMenusSetIsReadInListOrder() async throws {
        let c = try await coordinator()
        // Rows are newest first: t4, t3, t2, t1.
        XCTAssertEqual(c.ordered([.thread("t1"), .thread("t3"), .thread("t4")]),
                       [.thread("t4"), .thread("t3"), .thread("t1")])
    }

    /// The menu's captions come from the rows it will touch, so a mixed selection reads correctly.
    func testTheRowsBehindTheTargetsAreTheOnesTheMenuDescribes() async throws {
        let c = try await coordinator()
        let rows = c.rows(for: c.ordered([.thread("t1"), .thread("t3")]))
        XCTAssertEqual(rows.map(\.id), [.thread("t3"), .thread("t1")])
    }

    /// Reply from a row that is NOT the one in the pane answers that row's newest message, not the
    /// pane's. The pane holds t1 here, so an implementation reading `reading.messages.last` fails.
    func testReplyFromARowAnswersThatRowNotThePane() async throws {
        let c = try await coordinator()
        await c.select(.thread("t1"))

        await c.composeReply(to: .thread("t3")) { .reply(parentID: $0, accountId: $1) }

        XCTAssertEqual(c.composeIntent, .reply(parentID: "m3", accountId: Account.migratedID))
    }

    /// Reply is withheld only from a row that is nothing but drafts. A conversation holding a real
    /// message and a draft reply is the common case, and must still offer it.
    func testReplyIsWithheldOnlyFromARowOfNothingButDrafts() {
        func row(messages: Int, drafts: Int) -> MailRow {
            MailRow(id: .thread("t"), threadID: "t", participants: [], draftCount: drafts, subject: "S",
                    snippet: "", date: "", isUnread: false, isStarred: false, isInInbox: false, chips: [],
                    messageCount: messages)
        }
        XCTAssertTrue(MailListMenu.isOnlyDrafts([row(messages: 1, drafts: 1)]), "a message-mode draft row")
        XCTAssertTrue(MailListMenu.isOnlyDrafts([row(messages: 2, drafts: 2)]), "a thread of drafts only")
        XCTAssertFalse(MailListMenu.isOnlyDrafts([row(messages: 2, drafts: 1)]), "a real message and its draft reply")
        XCTAssertFalse(MailListMenu.isOnlyDrafts([row(messages: 1, drafts: 0)]))
    }

    func testTheGmailLinkForARowNamesThatRowsMessage() async throws {
        let c = try await coordinator()
        await c.select(.thread("t1"))
        let url = await c.gmailURL(for: .thread("t2"))
        XCTAssertEqual(url, GmailLink.url(messageID: "m2"))
    }

    /// A target with no row (it left the mailbox) has nothing to describe, and a repeated target is
    /// described once.
    func testRowsForSkipsUnlistedTargetsAndRepeats() async throws {
        let c = try await coordinator()
        let rows = c.rows(for: [.thread("t1"), .thread("gone"), .thread("t1"), .thread("t2")])
        XCTAssertEqual(rows.map(\.id), [.thread("t1"), .thread("t2")])
    }

    /// End to end through the coordinator, which is what the founder actually saw fail.
    func testTrashingFromInsideTheSelectionTrashesEveryRow() async throws {
        let c = try await coordinator()
        c.selectFromList([.thread("t1"), .thread("t2"), .thread("t3")])

        await c.perform(TrashAction.trash, on: c.ordered(c.selectedTargets))

        XCTAssertEqual(c.list.rows.map(\.id), [.thread("t4")])
    }
}
