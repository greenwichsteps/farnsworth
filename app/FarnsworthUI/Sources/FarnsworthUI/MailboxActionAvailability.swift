/// One action's user-facing name and glyph, for actions whose label depends on the thread's state.
struct ActionLabel: Equatable, Sendable {
    let title: String
    let icon: String

    /// The read toggle's caption, as a function of the state rather than a property of a row.
    ///
    /// The reading pane's per-message menu (GRE-476) asks the same question about ONE message, which
    /// `MailboxActionAvailability` cannot answer because it is built from a list row. Two spellings of
    /// one caption is how "Mark read" / "Mark as read" / "Mark as Read" happened before GRE-440.
    static func readToggle(isUnread: Bool) -> ActionLabel {
        isUnread ? ActionLabel(title: "Mark as Read", icon: "envelope.open")
                 : ActionLabel(title: "Mark as Unread", icon: "envelope.badge")
    }
}

/// What the app will let you do to a thread, and what each state-dependent action is called.
///
/// Three surfaces ask these questions — the window toolbar (`MailboxToolbar`), the menu bar
/// (`MailboxMenuCommands`) and the row context menu (`MailListView`) — and until GRE-440's review
/// each carried its own hand-made copy. They had already drifted: the same action was captioned
/// "Mark read", "Mark as read" and "Mark as Read" in the three places. This is the single answer, and
/// `MailboxActionAvailabilityTests` is what keeps it single. The requirement is explicit that the menu
/// must offer exactly what the toolbar offers, and maintaining that by eye is how a hand-copied
/// constant once mutated 200 -> 50 with the whole suite green.
///
/// It deliberately carries BOTH the selected target and the row: they are not the same question. A thread
/// selected in search results, or one that has just left the current mailbox, has a target with no row,
/// and triage must still work on it while label-scoped actions cannot be answered.
///
/// The target is a conversation or a single message (GRE-448). Every rule reads the row the list built
/// for that target, so a message row answers for that message alone.
struct MailboxActionAvailability: Equatable, Sendable {
    let target: MailTarget?
    /// The rows behind the selection: none, one, or several (GRE-194). Every state-dependent caption
    /// below reads ALL of them, because with four rows selected the question "is it unread" has no
    /// single answer and `BulkTriage` is where that is resolved.
    let rows: [MailRow]
    /// How many rows are SELECTED, which is not `rows.count`: a target can have no row (see below), and
    /// triage must still be offered for it.
    let selectionCount: Int

    /// The one row, when exactly one thing is selected AND it has a row. Nil for a multi-selection, so
    /// every question that only makes sense about a single conversation answers "no" for a batch by
    /// construction.
    ///
    /// Keyed on `selectionCount` and not on `rows.count`, which is what the first cut used and which
    /// made the sentence above FALSE: `rows` excludes row-less targets, so a two-target selection
    /// where a background sync had taken one row away left `rows.count == 1` and `row` non-nil.
    /// `canCategorize` then went true, the Categorize menu enabled, and every item in it dispatched
    /// through `act`, which guards on `selectedTarget` — nil for two targets — and returned in
    /// silence (review M2).
    var row: MailRow? { selectionCount == 1 ? rows.first : nil }

    /// Whether this is a bulk action, for the surfaces that word themselves differently.
    var isBulk: Bool { selectionCount > 1 }
    /// The NEWEST message on screen, which is what reply/reply-all/forward act on (the GRE-197 ruling).
    /// With threading off the pane holds one message, so this is that message. Nil until the reading
    /// pane has loaded, which is a different state from "nothing selected".
    let newestMessageID: String?
    /// Which account `newestMessageID` belongs to (fix round 1 on GRE-205 Task 8), read off the same
    /// `ReadingMessage` in the SAME assignment so the two can never disagree. `ComposeModel.Intent` now
    /// carries the account alongside every message id it names, and this is where the toolbar and menu
    /// bar get it from: `reading.messages.last`, not a fresh lookup, for the same reason the id itself
    /// is read from there rather than re-derived.
    let newestMessageAccountId: String?
    /// The mailbox on screen. Every other rule here reads the ROW, because what you may do to a thread
    /// is mostly a property of the thread. "Move to" is the exception: it is hidden in Trash, Spam and
    /// Sent, which is a fact about where you are standing, not about what you are looking at.
    let mailbox: SidebarItem?

    // `newestMessageAccountId` defaults to nil, like `mailbox` above it: the great majority of call
    // sites here (nearly every test in this file) are asking about triage or categorize, never reply,
    // so they have no message id to carry an account alongside either. The one path that matters --
    // the coordinator init below, which is what every real reply/forward/edit-draft actually reads --
    // sets both together, always, with no default.
    init(target: MailTarget?, row: MailRow?, newestMessageID: String?,
         newestMessageAccountId: String? = nil, mailbox: SidebarItem? = nil) {
        // A target with no row is ONE selected thing, not none: that is the search-results case this
        // type has carried since GRE-440.
        self.init(target: target, rows: [row].compactMap { $0 }, selectionCount: target == nil ? 0 : 1,
                  newestMessageID: newestMessageID, newestMessageAccountId: newestMessageAccountId, mailbox: mailbox)
    }

    init(target: MailTarget?, rows: [MailRow], selectionCount: Int, newestMessageID: String?,
         newestMessageAccountId: String? = nil, mailbox: SidebarItem? = nil) {
        self.target = target
        self.rows = rows
        self.selectionCount = selectionCount
        self.newestMessageID = newestMessageID
        self.newestMessageAccountId = newestMessageAccountId
        self.mailbox = mailbox
    }

    /// Reads the four facts off the coordinator. Called from inside a `body`, so every read is
    /// tracked by SwiftUI's observation and the surfaces re-evaluate together. `@MainActor` because
    /// the coordinator is; the memberwise init above stays isolation-free so the rules can be tested
    /// without one.
    @MainActor
    init(_ coordinator: MailboxCoordinator?) {
        // `selectedTarget` and not the selection's first member: it is nil for a multi-selection on
        // purpose, so nothing single-row can reach one row of four (GRE-194).
        self.target = coordinator?.selectedTarget
        self.rows = coordinator?.selectionRows ?? []
        self.selectionCount = coordinator?.selectedTargets.count ?? 0
        // Read off the SAME `ReadingMessage`, in the same statement pair, so the id and its account
        // can never come from two different messages (the GRE-440 re-review shape: one fact, one owner).
        // Not `messages.last`: that can be your own draft reply, which Reply must not answer (U1).
        let newest = coordinator?.reading.newestAnswerable
        self.newestMessageID = newest?.id
        self.newestMessageAccountId = newest?.accountId
        self.mailbox = coordinator?.selection
    }

    /// Anything that acts on the target regardless of where it currently lives: trash, the read and
    /// star toggles, Move to, Label, Categorize. The target is a whole conversation, or one message
    /// with threading off.
    var canTriage: Bool { selectionCount > 0 }

    /// Reply, reply-all and forward share one condition: there is a message to answer. There is no
    /// answering four conversations, and `selectFromList` clears the pane for a multi-selection, so
    /// this is already false for one; the count is named anyway rather than left to that invariant,
    /// since a rule that holds only because of a distant one is a rule waiting to be broken.
    ///
    /// Both `newestMessageID` and `newestMessageAccountId` are checked (fix round 1): the two are set
    /// together everywhere real, but a caller offering reply on an id with no account to build
    /// `ComposeModel.Intent` from would have nothing to construct one WITH, so this is the one place
    /// both are actually required at once, not merely usually present together.
    var canReply: Bool { selectionCount <= 1 && newestMessageID != nil && newestMessageAccountId != nil }

    /// Archiving is "remove INBOX", so it is meaningful only from the Inbox. Over a selection: offered
    /// when ANY of it is in the Inbox, and the action removes INBOX from all of them, which is a no-op
    /// for the rest.
    var canArchive: Bool { rows.contains { $0.isInInbox } }

    /// The exact inverse, so the two are never both withheld. They CAN now both be offered, for a
    /// mixed selection, which is right: it holds mail in the Inbox and mail out of it, and both
    /// actions have something to do.
    var canMoveToInbox: Bool { rows.contains { !$0.isInInbox } }

    /// Gmail's category tabs are INBOX-scoped: a thread that is not in the Inbox has no category to
    /// move between, and `recategorize` on one is a write with nothing to show for it (GRE-444).
    ///
    /// The same predicate as `canArchive` today, and deliberately its own property rather than a reuse.
    /// The row context menu already gated Categorize on `canArchive`, which happened to be right for the
    /// wrong reason, while the menu bar gated it on `canTriage` and offered it for any selection. Two
    /// surfaces, two rules, neither named after what it actually meant: the shape GRE-440 introduced
    /// this type to end.
    var canCategorize: Bool { row?.isInInbox == true }

    /// Whether "Move to" is offered at all (GRE-392, founder decision 2026-09-21).
    ///
    /// Hidden in Trash, Spam and Sent. Put Back and Not Spam already mean "move out of here" in the
    /// first two, and a second route to one action is how three captions for one action happened
    /// before. Sent is not a folder you move mail out of: a sent message carries SENT for good, so
    /// every destination there would leave it in Sent as well and the menu would be a promise the
    /// action cannot keep.
    ///
    /// Note this asks where the USER is, not where the thread is. A thread carrying TRASH that you
    /// reached from All Mail is still movable; it is the Trash MAILBOX that withholds the menu.
    var canMoveTo: Bool {
        guard canTriage else { return false }
        guard case .systemLabel(let id, _) = mailbox else { return true }
        return !["TRASH", "SPAM", "SENT"].contains(id)
    }

    /// Named for what pressing it DOES, not for the state it reports.
    /// Over a selection the direction is `BulkTriage`'s: the offered action is the one with something
    /// to do. For a single row that is the same answer it always gave.
    ///
    /// PAIRS, like `spamAction` and `trashAction`, and for the third time the same reason: a surface
    /// that reads the caption at render and the direction again at dispatch will eventually do the
    /// opposite of what it said (GRE-440 re-review, GRE-481). A bulk action makes that worse, not
    /// better, because "is it unread" now depends on four rows that a background sync can move
    /// independently.
    ///
    /// `starAction` carries the no-rows default that `spamAction` and `trashAction` do, and for the
    /// same reason. Without it `stars([])` is false and the caption came out "Unstar" over a selection
    /// whose rows have gone, where it had always read "Star" — an inversion nothing asked for. Read
    /// needs no such guard: `marksRead([])` is false, which is "Mark as Unread", which is what it
    /// already said (review M5).
    var readAction: ReadAction { BulkTriage.marksRead(rows) ? .read : .unread }
    var starAction: StarAction { rows.isEmpty || BulkTriage.stars(rows) ? .star : .unstar }
    /// The same shape as `starAction`, no-rows default included (GRE-524).
    var importantAction: ImportantAction { rows.isEmpty || BulkTriage.marksImportant(rows) ? .mark : .unmark }

    var readToggle: ActionLabel { readAction.label }
    var starToggle: ActionLabel { starAction.label }

    /// A PAIR, like Gmail's: report spam outside Spam, "Not Spam" inside it. A one-directional
    /// command silently no-ops in the Spam mailbox, re-adding a label the thread already carries,
    /// which is what the 2026-09-09 live-verify caught.
    /// Defaults to `.report` with no rows, as it always has: every surface gates this on `canTriage`,
    /// and captioning a disabled control "Not Spam" would name an action nobody asked for.
    var spamAction: SpamAction { rows.isEmpty || BulkTriage.reportsSpam(rows) ? .report : .notSpam }

    /// A PAIR, for the same reason as `spamAction` (GRE-481). `untrash` existed from GRE-372 with no
    /// caller in any surface, so mail that reached our Trash was recoverable only in Gmail web. Offering
    /// a one-directional "Trash" inside the Trash would be the same silent no-op ⇧⌘J used to be.
    /// Defaults to `.trash` with no row: every surface gates this on `canTriage` anyway, and captioning
    /// a disabled control "Move Back" would name an action the user never asked for.
    var trashAction: TrashAction { rows.isEmpty || BulkTriage.trashes(rows) ? .trash : .putBack }

    /// Whether the list's right-click menu shows its own "Move to Inbox" item, in the slot Archive takes
    /// for mail in the Inbox. Withheld when the menu's paired button already moves the mail out: Not
    /// Spam for spam, Put Back for trash (founder, 2026-09-29, the review's U2; a second route to one
    /// action is how three captions for one action happened before, GRE-392). Put Back is the one kept
    /// because it is the one that is right at the edges: a trashed draft goes back to Drafts, where
    /// Move to Inbox would file it in the Inbox, and only a thread's trashed messages come back.
    /// Asked of the ROWS, like both pairs, so trashed mail reached from All Mail gets the same menu.
    var menuOffersMoveToInbox: Bool { !canArchive && spamAction != .notSpam && trashAction != .putBack }
}

/// Trash and its inverse as ONE value carrying both direction and caption, so a menu left open across a
/// background sync cannot caption one and dispatch the other (the GRE-440 re-review lesson, which is why
/// `SpamAction` has this shape too).
enum TrashAction: Equatable, Sendable {
    case trash
    case putBack

    var label: ActionLabel {
        switch self {
        case .trash: ActionLabel(title: "Move to Trash", icon: "trash")
        // "Move Back", not "Put Back" (founder, 2026-09-29): it sits among Move to Inbox, Move to
        // Trash and Move to, and reads as one of them. The case keeps its old name.
        case .putBack: ActionLabel(title: "Move Back", icon: "arrow.uturn.backward")
        }
    }
}

/// The spam command as ONE value carrying both its direction and its caption.
///
/// They were two properties, and the toolbar read the caption at render but re-read the direction
/// inside the button's `Task`. A background sync moving the thread into Spam while that menu was open
/// then made a click on "Report Spam" run `notSpam`, adding INBOX: the opposite of what the user
/// pressed (GRE-440 re-review). Capture this once, then take the label AND the dispatch from it, and
/// the two cannot disagree however stale the menu is.
enum SpamAction: Equatable, Sendable {
    case report
    case notSpam

    var label: ActionLabel {
        switch self {
        case .report: ActionLabel(title: "Report Spam", icon: "exclamationmark.octagon")
        case .notSpam: ActionLabel(title: "Not Spam", icon: "checkmark.shield")
        }
    }
}

/// The read command as ONE value carrying its direction and its caption, the `SpamAction` shape.
enum ReadAction: Equatable, Sendable {
    case read
    case unread

    /// What the write does, so the caller cannot re-derive it and disagree with the caption.
    var marksRead: Bool { self == .read }
    var label: ActionLabel { ActionLabel.readToggle(isUnread: marksRead) }
}

/// Gmail's importance marker as ONE value carrying its direction and its caption (GRE-524), the
/// `StarAction` shape. Captioned as another Mac mail app and Gmail word it.
enum ImportantAction: Equatable, Sendable {
    case mark
    case unmark

    var marksThem: Bool { self == .mark }
    var label: ActionLabel {
        switch self {
        case .mark: ActionLabel(title: "Mark as Important", icon: "chevron.forward.2")
        case .unmark: ActionLabel(title: "Mark as Not Important", icon: "chevron.forward.2")
        }
    }
}

/// The star command as ONE value carrying its direction and its caption.
enum StarAction: Equatable, Sendable {
    case star
    case unstar

    var starsThem: Bool { self == .star }
    var label: ActionLabel {
        switch self {
        case .star: ActionLabel(title: "Star", icon: "star")
        case .unstar: ActionLabel(title: "Unstar", icon: "star.slash")
        }
    }
}
