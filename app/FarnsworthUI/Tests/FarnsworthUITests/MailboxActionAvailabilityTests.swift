import XCTest
import MailStore
@testable import FarnsworthUI

/// The rules behind "can I do this to the selected thread", which the toolbar, the menu bar and the
/// row context menu all ask. They were three hand-made copies until GRE-440's review; these tests are
/// what stops them drifting again.
final class MailboxActionAvailabilityTests: XCTestCase {
    private func row(inInbox: Bool = true, inSpam: Bool = false, inTrash: Bool = false,
                     unread: Bool = false, starred: Bool = false) -> MailRow {
        MailRow(id: .thread("t1"), threadID: "t1", participants: [Person(name: "A", address: "a@x.com")],
                subject: "S", snippet: "", date: "",
                  isUnread: unread, isStarred: starred, isInInbox: inInbox,
                  chips: [], messageCount: 1, isInSpam: inSpam, isInTrash: inTrash)
    }

    func testNothingIsOfferedWithNoSelection() {
        // Every menu item in `MailboxCommands` disables off these, so a nil coordinator during
        // onboarding/syncing must answer "no" to all of it rather than crash or offer a dead action.
        let a = MailboxActionAvailability(target: nil, row: nil, newestMessageID: nil)
        XCTAssertFalse(a.canTriage)
        XCTAssertFalse(a.canReply)
        XCTAssertFalse(a.canArchive)
        XCTAssertFalse(a.canMoveToInbox)
    }

    func testReplyNeedsALoADedMessageNotMerelyASelectedThread() {
        // The distinction that matters: a thread is selected but its bodies have not arrived, so
        // there is no message to reply TO. Gating reply on `canTriage` would offer a dead command.
        let a = MailboxActionAvailability(target: .thread("t1"), row: row(), newestMessageID: nil)
        XCTAssertTrue(a.canTriage)
        XCTAssertFalse(a.canReply)

        let loaded = MailboxActionAvailability(target: .thread("t1"), row: row(), newestMessageID: "m9",
                                               newestMessageAccountId: Account.migratedID)
        XCTAssertTrue(loaded.canReply)
    }

    /// `canReply` needs BOTH the id and its account (fix round 1 on GRE-205 Task 8): an id with no
    /// account to build `ComposeModel.Intent` from is not a state Reply can act on either.
    func testReplyAlsoNeedsTheMessagesAccountNotOnlyItsID() {
        let idOnly = MailboxActionAvailability(target: .thread("t1"), row: row(), newestMessageID: "m9")
        XCTAssertFalse(idOnly.canReply, "an id with no account is not enough to build an Intent")
    }

    func testArchiveIsOfferedOnlyFromTheInbox() {
        // Archiving means "remove INBOX", so it is meaningless on a thread that is already archived.
        XCTAssertTrue(MailboxActionAvailability(target: .thread("t1"), row: row(inInbox: true),
                                                newestMessageID: nil).canArchive)
        XCTAssertFalse(MailboxActionAvailability(target: .thread("t1"), row: row(inInbox: false),
                                                 newestMessageID: nil).canArchive)
    }

    func testMoveToInboxIsTheInverseOfArchive() {
        // The two must never both be offered, and never both be withheld, for a real thread.
        for inInbox in [true, false] {
            let a = MailboxActionAvailability(target: .thread("t1"), row: row(inInbox: inInbox),
                                              newestMessageID: nil)
            XCTAssertNotEqual(a.canArchive, a.canMoveToInbox,
                              "archive and restore disagree for isInInbox=\(inInbox)")
        }
    }

    func testTriageStaysAvailableWhenTheRowHasLeftTheList() {
        // A thread selected in search results, or one that just left the current mailbox, has a
        // selection with no row. Trash must still work: this is why the type carries BOTH.
        let a = MailboxActionAvailability(target: .thread("t1"), row: nil, newestMessageID: "m9")
        XCTAssertTrue(a.canTriage)
        // With no row there is no membership to read, so the INBOX-scoped action stays withheld.
        XCTAssertFalse(a.canArchive)
    }

    func testTheSpamActionIsAPairAndFlipsInsideSpam() {
        // A one-directional spam command silently no-ops inside Spam, re-adding a label the thread
        // already carries. Found in the 2026-09-09 live-verify; pinned here so it cannot come back.
        //
        // Asserts the ACTION, not only its caption. The caption was all this checked before, and the
        // re-review found the toolbar could show "Report Spam" while running `notSpam`: the label was
        // captured at render and the direction re-read later. One value now carries both.
        let outside = MailboxActionAvailability(target: .thread("t1"), row: row(inSpam: false),
                                                newestMessageID: nil).spamAction
        XCTAssertEqual(outside, .report)
        XCTAssertEqual(outside.label.title, "Report Spam")

        let inside = MailboxActionAvailability(target: .thread("t1"), row: row(inSpam: true),
                                               newestMessageID: nil).spamAction
        XCTAssertEqual(inside, .notSpam)
        XCTAssertEqual(inside.label.title, "Not Spam")
    }

    func testTheReadAndStarLabelsNameTheActionNotTheState() {
        // An unread thread offers "Mark as Read" — the menu says what pressing it DOES. Getting this
        // backwards is easy and invisible in a screenshot.
        let unread = MailboxActionAvailability(target: .thread("t1"), row: row(unread: true),
                                               newestMessageID: nil)
        XCTAssertEqual(unread.readToggle.title, "Mark as Read")
        let read = MailboxActionAvailability(target: .thread("t1"), row: row(unread: false),
                                            newestMessageID: nil)
        XCTAssertEqual(read.readToggle.title, "Mark as Unread")

        let starred = MailboxActionAvailability(target: .thread("t1"), row: row(starred: true),
                                                newestMessageID: nil)
        XCTAssertEqual(starred.starToggle.title, "Unstar")
        let plain = MailboxActionAvailability(target: .thread("t1"), row: row(starred: false),
                                              newestMessageID: nil)
        XCTAssertEqual(plain.starToggle.title, "Star")
    }
}

/// ⌘1…⌘9 over the sidebar's system mailboxes.
final class GoMenuNumberingTests: XCTestCase {
    private let inbox = SidebarItem.systemLabel(id: "INBOX", name: "Inbox")
    private let starred = SidebarItem.systemLabel(id: "STARRED", name: "Starred")
    private let sent = SidebarItem.systemLabel(id: "SENT", name: "Sent")
    private let drafts = SidebarItem.systemLabel(id: "DRAFT", name: "Drafts")

    func testMailboxesAreNumberedFromOneInSidebarOrder() {
        let n = GoMenuNumbering.number([inbox, starred, sent])
        XCTAssertEqual(n.map(\.digit), [1, 2, 3])
        XCTAssertEqual(n.map(\.item), [inbox, starred, sent])
    }

    func testATransientOutboxRowDoesNotRenumberTheMailboxesAroundIt() {
        // THE load-bearing case. `SidebarModel.systemOrder` puts Outbox between Sent and Drafts, and
        // it appears only while a send is queued. Numbering by raw position made ⌘4 mean Outbox and
        // shifted Drafts, All Mail, Important, Spam and Trash by one, mid-session, silently.
        let quiet = GoMenuNumbering.number([inbox, starred, sent, drafts])
        let sending = GoMenuNumbering.number([inbox, starred, sent, .outbox, drafts])
        func digit(_ n: [GoMenuNumbering.Entry], _ item: SidebarItem) -> Int? {
            n.first { $0.item == item }?.digit
        }
        for item in [inbox, starred, sent, drafts] {
            XCTAssertEqual(digit(quiet, item), digit(sending, item),
                           "\(item.displayName) changed digit when the Outbox appeared")
        }
        XCTAssertEqual(digit(sending, drafts), 4)
    }

    func testTheOutboxItselfCarriesNoShortcut() {
        // It has no stable digit to own, and it is not a mailbox.
        let n = GoMenuNumbering.number([inbox, .outbox])
        XCTAssertNil(n.first { $0.item == .outbox }?.digit)
    }

    func testNumberingStopsAtNine() {
        // ⌘0 is not part of the convention either reference uses, so the tenth mailbox onward is
        // reachable only through Go to Folder… (⇧⌘O), which is why that item exists.
        let many = (1...12).map { SidebarItem.userLabel(UserLabel(account: Account.migratedID, labelID: "L\($0)", name: "L\($0)")) }
        let n = GoMenuNumbering.number(many)
        XCTAssertEqual(n.compactMap(\.digit), Array(1...9))
        XCTAssertNil(n.last?.digit)
    }
}

/// The two coordinator-level facts the menu bar depends on that no pure test can reach.
@MainActor
final class MailboxActionCoordinatorTests: XCTestCase {
    func testAModalOwnsTheWindowButAComposeWindowDoesNot() async throws {
        // `isBlocked` in the menu bar is built on this. Dropping the folder picker puts every
        // accelerator live behind it again, which is how ⌘⌫ trashed a thread behind a sheet.
        let c = MailboxCoordinator(store: try MailStore())
        XCTAssertFalse(c.isModalPresented)

        // Compose is deliberately NOT a modal any more. It opens its own window, so the mailbox
        // window is not key, its `focusedSceneValue` is not current, and the Message menu disables
        // itself without this list's help. `composeIntent` is cleared the instant the window opens,
        // so gating on it would have gated nothing in any case.
        c.compose(.new(to: ""))
        XCTAssertFalse(c.isModalPresented, "compose blocked the menu bar from another window")
        c.composeIntent = nil

        c.requestGoToFolder()
        XCTAssertTrue(c.isModalPresented, "the folder picker must block the menu bar")
        c.dismissFolderPicker()
        XCTAssertFalse(c.isModalPresented)
    }

    func testReplyTargetsTheNewestMessageInTheOpenThread() async throws {
        // The GRE-197 ruling: reply, reply-all and forward answer the NEWEST message. The reading pane
        // orders oldest-first, so this is `.last`, and `.first` would silently reply to the start of
        // the conversation with every test still green. Nothing pinned it before this.
        //
        // Also pins `newestMessageAccountId` (fix round 1 on GRE-205 Task 8), read from the SAME
        // `ReadingMessage` in the SAME assignment as the id: `ComposeModel.Intent` cannot be built
        // without it, so a coordinator that ever set one without the other would leave Reply silently
        // unable to construct one, or worse, able to construct one with the wrong account.
        let s = try MailStore()
        try await s.upsertLabels([Label(id: "INBOX", name: "INBOX", type: "system")])
        try await s.upsertThreads([Thread(id: "t1")])
        try await s.upsertMessages([
            Message(id: "older", threadId: "t1", sender: "a@x.com", subject: "S", snippet: "1",
                    internalDate: Date(timeIntervalSince1970: 100)),
            Message(id: "newer", threadId: "t1", sender: "b@x.com", subject: "S", snippet: "2",
                    internalDate: Date(timeIntervalSince1970: 200)),
        ])
        try await s.upsertMessageLabels([MessageLabel(messageId: "older", labelId: "INBOX"),
                                         MessageLabel(messageId: "newer", labelId: "INBOX")])
        for id in ["older", "newer"] {
            try await s.setBody(MessageBody(messageId: id, html: nil, plain: id), messageID: id)
        }
        let c = MailboxCoordinator(store: s)
        await c.start()
        await c.select(.thread("t1"))

        let a = MailboxActionAvailability(c)
        XCTAssertEqual(a.newestMessageID, "newer")
        XCTAssertEqual(a.newestMessageAccountId, Account.migratedID)
    }
}

// MARK: - GRE-444: Categorize is Inbox-scoped on every surface

extension MailboxActionAvailabilityTests {
    /// Gmail's category tabs are INBOX-scoped, so `recategorize` on an archived thread is a write with
    /// nothing to show for it. The menu bar offered it for ANY selection while the row context menu
    /// gated it on the archive rule; two surfaces, two answers.
    func testCategorizeIsOfferedOnlyFromTheInbox() {
        let inInbox = MailboxActionAvailability(target: .thread("t1"), row: row(inInbox: true),
                                                newestMessageID: nil)
        XCTAssertTrue(inInbox.canCategorize)

        let archived = MailboxActionAvailability(target: .thread("t1"), row: row(inInbox: false),
                                                 newestMessageID: nil)
        XCTAssertFalse(archived.canCategorize, "an archived thread has no category to move between")
    }

    /// A selected thread with no row (a search hit, or one that just left the mailbox) cannot be
    /// answered for, and must not be offered a write that needs Inbox membership.
    func testCategorizeIsWithheldWithNoRow() {
        XCTAssertFalse(MailboxActionAvailability(target: .thread("t1"), row: nil,
                                                 newestMessageID: nil).canCategorize)
        XCTAssertFalse(MailboxActionAvailability(target: nil, row: nil,
                                                 newestMessageID: nil).canCategorize)
    }
}

// MARK: - GRE-481: taking mail back out of the Trash

extension MailboxActionAvailabilityTests {
    /// A PAIR, exactly like `spamAction`, and for the same reason. `MailboxCoordinator.untrash` had
    /// existed since GRE-372 with NO caller anywhere in the UI, so mail that reached our Trash could
    /// only be recovered in Gmail web. That went unnoticed until GRE-476 asked the founder to choose
    /// between deleting a draft and trashing it recoverably, and they chose recoverable.
    func testTrashBecomesPutBackInsideTheTrash() {
        let outside = MailboxActionAvailability(target: .thread("t1"), row: row(inTrash: false),
                                                newestMessageID: nil)
        XCTAssertEqual(outside.trashAction, .trash)

        let inside = MailboxActionAvailability(target: .thread("t1"), row: row(inTrash: true),
                                               newestMessageID: nil)
        XCTAssertEqual(inside.trashAction, .putBack)
    }

    /// The captions must differ, or the pair buys nothing: pressing a button labelled "Trash" on a
    /// thread already in the Trash is the silent no-op that made ⇧⌘J a one-way trip before GRE-440.
    /// U2 (founder, 2026-09-29): the right-click menu showed "Move to Inbox" beside "Put Back" in the
    /// Trash, two routes to one action, and Move to Inbox is the wrong one for a trashed draft.
    func testTheMenusMoveToInboxGivesWayToPutBackAndNotSpam() {
        func offers(_ r: MailRow) -> Bool {
            MailboxActionAvailability(target: .thread("t1"), row: r, newestMessageID: nil).menuOffersMoveToInbox
        }
        XCTAssertTrue(offers(row(inInbox: false)), "archived mail: Move to Inbox is the way back")
        XCTAssertFalse(offers(row(inInbox: true)), "Inbox mail gets Archive in that slot")
        XCTAssertFalse(offers(row(inInbox: false, inTrash: true)), "trash: Put Back is the way out")
        XCTAssertFalse(offers(row(inInbox: false, inSpam: true)), "spam: Not Spam is the way out")
    }

    func testTheTwoDirectionsAreCaptionedDifferently() {
        XCTAssertNotEqual(TrashAction.trash.label, TrashAction.putBack.label)
        XCTAssertEqual(TrashAction.trash.label.title, "Move to Trash")
        XCTAssertEqual(TrashAction.putBack.label.title, "Move Back")
    }

    /// With no selection there is no row, and the pair must still answer something safe. Trash is the
    /// right default: every surface gates it on `canTriage` anyway, and defaulting to Put Back would
    /// caption a disabled control as an action the user never asked for.
    func testWithNoRowTheActionDefaultsToTrash() {
        XCTAssertEqual(MailboxActionAvailability(target: nil, row: nil, newestMessageID: nil).trashAction,
                       .trash)
    }

    // MARK: Move to (GRE-392)

    /// Hidden where "move" is ill-defined. Put Back and Not Spam already mean "move out of here" in
    /// Trash and Spam, and a sent message carries SENT whatever you do to it.
    func testMoveToIsHiddenInTrashSpamAndSent() {
        for id in ["TRASH", "SPAM", "SENT"] {
            let a = MailboxActionAvailability(target: .thread("t1"), row: row(), newestMessageID: nil,
                                              mailbox: .systemLabel(id: id, name: id))
            XCTAssertFalse(a.canMoveTo, "Move to was offered in \(id)")
        }
    }

    func testMoveToIsOfferedEverywhereElse() {
        let elsewhere: [SidebarItem] = [.systemLabel(id: "INBOX", name: "Inbox"),
                                        .systemLabel(id: "STARRED", name: "Starred"),
                                        .allMail, .category(.promotions),
                                        .userLabel(UserLabel(account: Account.migratedID, labelID: "MERC", name: "Mercury"))]
        for item in elsewhere {
            let a = MailboxActionAvailability(target: .thread("t1"), row: row(), newestMessageID: nil,
                                              mailbox: item)
            XCTAssertTrue(a.canMoveTo, "Move to was withheld in \(item)")
        }
    }

    /// It asks where the USER is, not where the thread is: a trashed thread reached from All Mail is
    /// still movable, and it is the Trash MAILBOX that withholds the menu.
    func testMoveToFollowsTheMailboxNotTheRow() {
        let a = MailboxActionAvailability(target: .thread("t1"), row: row(inTrash: true),
                                          newestMessageID: nil, mailbox: .allMail)
        XCTAssertTrue(a.canMoveTo)
    }

    func testMoveToNeedsSomethingSelected() {
        let a = MailboxActionAvailability(target: nil, row: nil, newestMessageID: nil,
                                          mailbox: .systemLabel(id: "INBOX", name: "Inbox"))
        XCTAssertFalse(a.canMoveTo)
    }
}

/// What the toolbar and the menu bar offer over SEVERAL selected rows (GRE-194).
final class BulkActionAvailabilityTests: XCTestCase {
    private func row(_ id: String, inInbox: Bool = true, inSpam: Bool = false, inTrash: Bool = false,
                     unread: Bool = false, starred: Bool = false) -> MailRow {
        MailRow(id: .thread(id), threadID: id, participants: [], subject: "S", snippet: "", date: "",
                isUnread: unread, isStarred: starred, isInInbox: inInbox, chips: [],
                messageCount: 1, isInSpam: inSpam, isInTrash: inTrash)
    }

    private func over(_ rows: [MailRow], newestMessageID: String? = nil,
                      newestMessageAccountId: String? = nil, mailbox: SidebarItem? = nil) -> MailboxActionAvailability {
        // `target` is nil for a multi-selection by construction, which is the whole point: nothing
        // single-row can reach one row of several.
        MailboxActionAvailability(target: rows.count == 1 ? rows[0].id : nil, rows: rows,
                                  selectionCount: rows.count, newestMessageID: newestMessageID,
                                  newestMessageAccountId: newestMessageAccountId, mailbox: mailbox)
    }

    func testTriageIsOfferedOverSeveralRows() {
        XCTAssertTrue(over([row("a"), row("b"), row("c")]).canTriage)
    }

    /// There is no answering four conversations. `selectFromList` clears the pane for a
    /// multi-selection, so `newestMessageID` would be nil anyway; the count is named in the rule so it
    /// does not depend on that distant invariant staying true.
    func testReplyIsNotOfferedOverSeveralRowsEvenWithAMessageLoaded() {
        XCTAssertFalse(over([row("a"), row("b")], newestMessageID: "m1", newestMessageAccountId: Account.migratedID).canReply)
        XCTAssertTrue(over([row("a")], newestMessageID: "m1", newestMessageAccountId: Account.migratedID).canReply)
    }

    func testArchiveIsOfferedWhenAnyOfTheSelectionIsInTheInbox() {
        XCTAssertTrue(over([row("a", inInbox: false), row("b", inInbox: true)]).canArchive)
    }

    func testArchiveIsWithheldWhenNoneOfItIs() {
        XCTAssertFalse(over([row("a", inInbox: false), row("b", inInbox: false)]).canArchive)
    }

    /// A mixed selection genuinely has something to do in BOTH directions, so both being offered is
    /// right. What must never happen is both being withheld.
    func testAMixedSelectionOffersArchiveAndMoveToInbox() {
        let a = over([row("a", inInbox: true), row("b", inInbox: false)])
        XCTAssertTrue(a.canArchive)
        XCTAssertTrue(a.canMoveToInbox)
    }

    func testOneUnreadRowMakesTheMenuSayMarkAsRead() {
        let a = over([row("a"), row("b", unread: true)])
        XCTAssertEqual(a.readAction, .read)
        XCTAssertEqual(a.readToggle.title, "Mark as Read")
    }

    func testAnAllReadSelectionSaysMarkAsUnread() {
        XCTAssertEqual(over([row("a"), row("b")]).readAction, .unread)
    }

    func testOneUnstarredRowMakesTheMenuSayStar() {
        XCTAssertEqual(over([row("a", starred: true), row("b")]).starAction, .star)
        XCTAssertEqual(over([row("a", starred: true), row("b")]).starToggle.title, "Star")
    }

    func testAnAllStarredSelectionSaysUnstar() {
        XCTAssertEqual(over([row("a", starred: true), row("b", starred: true)]).starAction, .unstar)
    }

    func testOneRowOutsideTheTrashMakesTheMenuSayMoveToTrash() {
        XCTAssertEqual(over([row("a", inTrash: true), row("b")]).trashAction, .trash)
    }

    func testAnAllTrashedSelectionSaysPutBack() {
        XCTAssertEqual(over([row("a", inTrash: true), row("b", inTrash: true)]).trashAction, .putBack)
    }

    /// The documented default with no rows at all, unchanged by this work: every surface gates these on
    /// `canTriage` anyway, and captioning a disabled control "Move Back" or "Not Spam" would name an
    /// action nobody asked for.
    func testWithNoRowsTheDefaultsAreStillTrashAndReport() {
        let a = over([])
        XCTAssertEqual(a.trashAction, .trash)
        XCTAssertEqual(a.spamAction, .report)
    }

    /// A target with no row is ONE selected thing, not none: the search-results case this type has
    /// carried since GRE-440. Triage must still be offered for it.
    func testASelectedTargetWithNoRowStillTriages() {
        let a = MailboxActionAvailability(target: .thread("t1"), row: nil, newestMessageID: nil)
        XCTAssertTrue(a.canTriage)
        XCTAssertFalse(a.canArchive, "a row-less target cannot answer a label-scoped question")
    }

    /// The pane has to say what is selected rather than keep the last conversation up behind a toolbar
    /// that now acts on four.
    func testThePaneNamesHowManyRowsAreSelected() {
        XCTAssertEqual(BulkTriage.selectionSummary(count: 4, mode: .conversations),
                       "4 conversations selected")
        XCTAssertEqual(BulkTriage.selectionSummary(count: 4, mode: .messages),
                       "4 messages selected")
    }
}

/// The three availability defects the whole-branch review found (GRE-194).
final class BulkAvailabilityHazardTests: XCTestCase {
    private func row(_ id: String) -> MailRow {
        MailRow(id: .thread(id), threadID: id, participants: [], subject: "S", snippet: "", date: "",
                isUnread: false, isStarred: false, isInInbox: true, chips: [], messageCount: 1)
    }

    /// `row`'s doc says "nil for a multi-selection". Keyed on `rows.count` that was FALSE, because
    /// `rows` excludes row-less targets: two selected, one row taken away by a background sync, and
    /// `row` came back non-nil. `canCategorize` then went true, the menu enabled, and every item in it
    /// dispatched through a single-target helper that returned in silence (review M2).
    func testTwoSelectedThingsNeverLookLikeOneEvenIfOnlyOneHasARow() {
        let a = MailboxActionAvailability(target: nil, rows: [row("t1")], selectionCount: 2,
                                          newestMessageID: nil)
        XCTAssertNil(a.row)
        XCTAssertFalse(a.canCategorize, "Categorize was offered over a selection it cannot act on")
    }

    func testOneSelectedThingWithARowStillAnswersSingleRowQuestions() {
        let a = MailboxActionAvailability(target: .thread("t1"), rows: [row("t1")], selectionCount: 1,
                                          newestMessageID: nil)
        XCTAssertNotNil(a.row)
        XCTAssertTrue(a.canCategorize)
    }

    /// With no rows the star caption had always read "Star"; keying it on `BulkTriage.stars([])`
    /// silently made it "Unstar". Its two siblings were given the no-rows default deliberately and
    /// this one was not (review M5).
    func testWithNoRowsTheStarActionStillOffersToStar() {
        let a = MailboxActionAvailability(target: .thread("t1"), rows: [], selectionCount: 1,
                                          newestMessageID: nil)
        XCTAssertEqual(a.starAction, .star)
        XCTAssertEqual(a.starToggle.title, "Star")
        // Read needs no such guard: its empty answer was already "Mark as Unread" and still is.
        XCTAssertEqual(a.readAction, .unread)
    }
}
