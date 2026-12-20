/// Which pane owns the arrow keys (GRE-472).
///
/// One value rather than a `Bool` per pane, and that is the whole point: `@FocusState` bindings are
/// independent, so two of them can each believe they hold focus, and SwiftUI re-applies whichever it
/// re-evaluates. Shipping it as two Bools gave exactly that, and clicking a message could no longer
/// take the arrows back from the sidebar (founder, 2026-09-22). A single optional can only name one
/// pane, so exclusivity is a property of the type rather than something the views have to maintain
/// between them.
enum MailboxPane: Hashable {
    case sidebar
    case list
}

/// Whether the message list should take keyboard focus now (GRE-472).
///
/// Apple Mail gives the message list keyboard focus, so arrows walk the mail immediately on launch
/// without a click. Ours never did: nothing in `FarnsworthUI` asked for focus at all, so AppKit chose,
/// and on a fresh launch or after a menu interaction it chose the sidebar. Pressing up or down walked
/// the MAILBOXES until you clicked a message. It was first reported as a dark-mode defect, and it is
/// neither dark-specific nor a regression: the founder had been clicking messages in light mode, so
/// light "worked" by accident, and the dark run reached the appearance switch through a menu, which
/// does not move first responder.
///
/// The rule is that the FIRST evaluation is the only one that can take focus, and it takes it only if
/// the list already has rows. Everything after it is refused.
///
/// The first version armed the attempt until the list first became non-empty, which reads as more
/// helpful and is an ambush. This account sits at inbox zero, so the launch pass would find no rows,
/// stay armed, and then fire on whatever made the list non-empty first: typing in the search field,
/// which would pull focus out of it mid-word (review I3). At inbox zero there is nothing to arrow
/// through anyway, so declining is both safer and correct.
///
/// Refusing every later evaluation is the half that matters more than the fix. Re-taking focus on
/// list changes would yank it out of the sidebar the instant the user clicked a mailbox, and out of
/// the search field on every keystroke that narrowed the results, which is worse than arrows walking
/// the mailboxes.
///
/// A named type rather than three lines inside the view because a rule that lives only in a SwiftUI
/// modifier is invisible to the suite: this codebase has twice watched one get deleted with
/// everything still green (GRE-474 item 1, and GRE-414's undo registration).
struct ListFocusPolicy {
    private(set) var isSpent = false

    /// Call on every list change, including the first. Returns true at most once, ever.
    mutating func shouldTakeFocus(rowCount: Int) -> Bool {
        guard !isSpent else { return false }
        isSpent = true
        return rowCount > 0
    }
}

/// Whether a rebuilt message list takes keyboard focus back. The list gets a new table for another
/// mailbox's rows (`MailListModel.listIdentity`), and the old table takes focus with it when it goes.
/// It returns to the list only if the list was the last pane to hold it and nothing holds it now, so a
/// mailbox clicked in the sidebar keeps the sidebar's focus, as before.
struct ListRebuildFocus {
    private var listHadItLast = false

    /// Call on every focus change. `nil` (the old table going, or focus leaving the panes) says nothing
    /// about who had it last, so it is not recorded.
    mutating func note(_ pane: MailboxPane?) {
        guard let pane else { return }
        listHadItLast = pane == .list
    }

    func shouldRefocus(current: MailboxPane?) -> Bool { current == nil && listHadItLast }
}
