import SwiftUI

/// The three-pane column widths, in one place so `SidebarCollapsePolicy` can be checked against them.
///
/// They were literals inside `RootView` until a threshold silently stopped being reachable: with the
/// detail minimum at 400 the window cannot get below ~780 while all three columns show, so a collapse
/// threshold of 700 could never fire and the sidebar never collapsed (measured 2026-09-10). Nothing
/// failed — the feature was simply dead. `SidebarCollapsePolicyTests` now asserts the relationship.
public enum MailboxColumns {
    public static let sidebarMin: CGFloat = 150
    /// The ideals open at the minimums (founder, 2026-11-28: the reading pane gets the room).
    public static let sidebarIdeal: CGFloat = 150
    public static let sidebarMax: CGFloat = 320

    public static let listMin: CGFloat = 220
    public static let listIdeal: CGFloat = 220
    public static let listMax: CGFloat = 560

    /// 400 until GRE-432: the reading-pane toolbar was 7 non-compressing controls INSIDE this column,
    /// and below 400 its leading Archive button was sheared off by the pane edge. Those actions are now
    /// in the window toolbar, where macOS owns overflow, so this only has to hold a rendered message.
    public static let detailMin: CGFloat = 320

    /// Narrowest window with all three columns visible, as MODELLED from the column minimums.
    ///
    /// The real floor is a little higher — measured 779 against this 770 on 2026-09-10 — because the
    /// split view's own dividers and chrome are not in the model and cannot be derived from it. That
    /// gap is why `SidebarCollapsePolicy.collapseBelow` is required to clear this by a margin rather
    /// than merely exceed it: a threshold between 770 and 779 would satisfy the arithmetic and still
    /// be unreachable in the running app.
    public static var threeColumnFloor: CGFloat { sidebarMin + listMin + detailMin }

    /// How far above `threeColumnFloor` a collapse threshold must sit to be genuinely reachable.
    /// 25 covers the ~9pt measured gap with room to spare.
    public static let floorModellingMargin: CGFloat = 25
    /// Narrowest window once the sidebar has collapsed.
    public static var twoColumnFloor: CGFloat { listMin + detailMin }

    /// How far a selected or drop-targeted row's treatment is inset from each edge of its column.
    ///
    /// Measured, not chosen: the native sidebar selection pill runs x=11..209 inside a x=0..219
    /// column on the running app, and Apple Mail insets its message-list selection by the same 10pt
    /// (column x=198..493, selection x=208..483). Shared by the message list and the sidebar because
    /// the two sit side by side and a mismatch reads as a misalignment down the window.
    public static let selectionInset: CGFloat = 10

    /// Corner radius for those same treatments, continuous style.
    ///
    /// Mail's corner resolves over about 7pt with roughly a point of antialiasing uncertainty, so 8
    /// is inside the measurement error, and 8 is already what the drop-target highlight used.
    public static let selectionCornerRadius: CGFloat = 8

    /// Where a sidebar row's own icon starts, measured rather than assumed: `RowOverflowTests` renders
    /// the real `SidebarView` (a `List` in the system sidebar style) and finds an unselected row's icon
    /// at 16.5pt from the column's leading edge, a value the List's own default row insets produce and
    /// nothing in this codebase sets directly. Anything meant to line up with the rows -- the account
    /// scope picker's icon (A2), the status bar's text when it lives in the sidebar (A3) -- uses this
    /// constant rather than a separately guessed padding, so the two cannot drift apart on their own.
    public static let sidebarContentLeading: CGFloat = 16

    /// The width of the slot a sidebar row's icon is centred in, and the gap before its title, measured
    /// with the sidebar inside a `NavigationSplitView` as the window has it (2026-11-06): the rows'
    /// icons centre at ~28pt and their titles start at ~47pt. A bare `List` measures differently (its
    /// icons at 16.5), which is how the picker, outside the list, sat ~4pt left of the row icons live
    /// while the old test passed. The scope picker uses these so its icon and title sit on the rows'.
    public static let sidebarIconSlot: CGFloat = 24
    public static let sidebarIconGap: CGFloat = 7

    /// Where a message list row's own content starts (the unread-dot column in `MailRowView`), measured
    /// the same way as `sidebarContentLeading`: `RowOverflowTests` renders the real `MailListView` and
    /// finds an unread row's dot converging on 16.0pt from the column's leading edge. A separate constant
    /// from `sidebarContentLeading` even though the two currently measure equal, because they describe
    /// two different columns with two different `List` configurations that happen to agree today, not a
    /// single shared value -- the status bar's leading inset when it lives over the message list uses
    /// this one (A3).
    public static let listContentLeading: CGFloat = 16

    /// Where the toolbar band starts, so the sidebar runs unbroken to the top of the window.
    ///
    /// Why the band is inset at all, and why a full-width one was tried and abandoned, is recorded on
    /// `SplitToolbarBand` in `WindowChrome.swift`. Nothing is added past the measured edge: macOS 26
    /// needed 24pt to clear the glass panel's shadow (`panelShadowReach`, deleted with the panel).
    ///
    /// Pure and testable because the inline version could not be: a wrong `sidebarVisible` gate leaves
    /// a stale inset gap when the sidebar collapses, and nothing in the suite could see it.
    static func bandInset(sidebarTrailing: CGFloat, sidebarVisible: Bool) -> CGFloat {
        // A collapsed sidebar stops reporting geometry, so the tracked edge keeps its last expanded
        // value, which would inset the band past a sidebar that is no longer there.
        guard sidebarVisible else { return 0 }
        // The first layout pass can report a transient negative or zero.
        return max(sidebarTrailing, 0)
    }
}
