import SwiftUI

/// Pure policy: at what window width should the sidebar get out of the way (GRE-428).
///
/// Why this exists at all. A three-column `NavigationSplitView` shrinks only the DETAIL column as the
/// window narrows; once that hits its minimum the window stops dead, and the sidebar and list never
/// give up a point. Measured on the real app 2026-09-10: at a 800pt window the columns sat at
/// 228 / 499 / 300, and dragging could go no further. Lowering the column minimums does not move that
/// floor, because the sidebar and list are nowhere near their minimums when the drag stops. The only
/// thing that makes the window meaningfully slimmer is dropping to two columns, which is what Apple
/// Mail does.
///
/// `nil` is the interesting return value: between the two thresholds the policy has NO opinion, so a
/// manual toggle survives. A policy that answered at every width would immediately undo the user —
/// collapse at 900 and the next layout pass would re-expand it.
public enum SidebarCollapsePolicy {
    /// Below this the sidebar is more cost than benefit: the list and reading pane need the room.
    ///
    /// It MUST sit above `MailboxColumns.threeColumnFloor` or it can never fire — the window cannot
    /// reach a width the three visible columns do not allow, so the sidebar would never collapse and
    /// the drag would just stop at the floor. That is exactly what a threshold of 700 did against a
    /// floor of 779. Pinned by `testTheCollapseThresholdIsReachable`.
    ///
    /// Both numbers came DOWN with GRE-432: moving the reading-pane actions into the window toolbar
    /// dropped `detailMin` 400 -> 320, so the three-column floor went 770 -> 690, and a threshold of
    /// 820 would have hidden the sidebar while all three columns still fitted comfortably.
    public static let collapseBelow: CGFloat = 760
    /// Above this there is room for all three columns again. The gap from `collapseBelow` is the
    /// hysteresis that stops a slow drag flapping the sidebar in and out.
    ///
    /// 820, down from 900: the founder's rule is that the sidebar comes back BEFORE the window reaches
    /// half the screen. Their display is 1710pt, so half is 855 and 900 sat above it — the sidebar
    /// stayed collapsed through a half-screen window, which is a width with ample room for all three
    /// columns (the floor is `threeColumnFloor` 690, plus the 25pt modelling margin).
    ///
    /// That rule and a wide dead band cannot both be had: `collapseBelow` is 760 by founder decision,
    /// so anything under 855 leaves at most a 95pt band. 820 takes 60 and keeps a 35pt cushion under
    /// half-screen.
    ///
    /// The rule is display-relative and this constant is not, which is the honest limitation. On a
    /// narrow display — 1440pt, half 720 — half-screen is itself below the three-column floor plus
    /// margin, so no value could satisfy it: three columns genuinely do not fit in half that screen.
    public static let expandAbove: CGFloat = 820

    public static func visibility(forWidth width: CGFloat) -> NavigationSplitViewVisibility? {
        if width < collapseBelow { return .doubleColumn }   // sidebar hidden, list + reading pane
        if width > expandAbove { return .all }
        return nil                                          // dead band: leave whatever is on screen
    }
}
