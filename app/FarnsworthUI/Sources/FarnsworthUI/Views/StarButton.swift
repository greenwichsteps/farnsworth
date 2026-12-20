import SwiftUI

/// The star affordance, shared by the thread list row (thread-level) and the conversation view
/// (message-level) — the two places Gmail desktop puts one.
///
/// Always visible, hollow when unstarred. What shipped before was an `if isStarred { Image(...) }`
/// INDICATOR with no gesture at all — not clickable in either direction, and invisible entirely when
/// the thread was unstarred, so the only ways to star anything were the right-click menu and ⇧⌘L
/// (founder live-verify, 2026-09-09).
///
/// The resting colour is full-strength, NOT dimmed. It was `textMuted` at 45% opacity, which computes
/// to 1.82:1 against the light ground and 2.04:1 against the dark one — under WCAG 1.4.11's 3:1 for a
/// meaningful graphic, on the very affordance this control exists to make findable. Full strength is
/// 4.69:1 / 5.31:1.
struct StarButton: View {
    let isStarred: Bool
    /// Colours come from the call site because a selected thread row sits on the system selection
    /// blue and must use `onSelection`, not the accent (the GRE-396 lesson).
    let starredColor: Color
    let emptyColor: Color
    let action: () async -> Void

    var body: some View {
        Button { Task { await action() } } label: {
            Image(systemName: isStarred ? "star.fill" : "star")
                .font(DSFont.sans(FontSize.xs))
                .foregroundStyle(isStarred ? starredColor : emptyColor)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(isStarred ? "Unstar" : "Star")
    }
}
