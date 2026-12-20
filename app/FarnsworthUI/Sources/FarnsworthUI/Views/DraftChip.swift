import SwiftUI

/// The Draft badge (GRE-468). Mirrors `SentChip` so the two read as one family, and carries the same
/// stroke for the same reason: light `surfaceRaised` is #FFFFFF, the same as the pane ground, so
/// without it the pill has no visible edge (GRE-432 lesson 1).
///
/// Tinted with `danger` rather than `textMuted`, because a draft is the one row in a conversation
/// that is NOT a message: it was never sent, and reading it as one is the defect this exists to fix.
struct DraftChip: View {
    @Environment(\.palette) private var palette

    var body: some View {
        Text("Draft")
            .font(DSFont.sans(FontSize.xs))
            .foregroundStyle(palette.danger.color)
            .lineLimit(1)
            // A chip is a LABEL, not content: it must never absorb the row's width pressure. Without
            // this the text wrapped one letter per line into a tall vertical pill at narrow widths
            // (founder screenshot, 2026-09-22). `RowChip` in the message list already guarded this;
            // these two did not.
            .fixedSize()
            .padding(.horizontal, Space.s2)
            .padding(.vertical, 2)
            .background(Capsule().fill(palette.surfaceRaised.color))
            .overlay(Capsule().stroke(palette.danger.color.opacity(0.4), lineWidth: 1))
    }
}
