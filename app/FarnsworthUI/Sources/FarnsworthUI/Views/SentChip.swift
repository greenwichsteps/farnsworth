import SwiftUI

/// Marks a message you sent (GRE-447, parity with other Mac mail apps). Driven by Gmail's SENT label.
struct SentChip: View {
    @Environment(\.palette) private var palette

    var body: some View {
        Text("Sent")
            .font(DSFont.sans(FontSize.xs))
            .foregroundStyle(palette.textMuted.color)
            .lineLimit(1)
            // A chip is a LABEL, not content: it must never absorb the row's width pressure. Without
            // this the text wrapped one letter per line into a tall vertical pill at narrow widths
            // (founder screenshot, 2026-09-22). `RowChip` in the message list already guarded this;
            // these two did not.
            .fixedSize()
            .padding(.horizontal, Space.s2)
            .padding(.vertical, 2)
            .background(Capsule().fill(palette.surfaceRaised.color))
            // Light `surfaceRaised` is #FFFFFF, the same as the pane ground, so without the stroke the
            // pill has no visible edge. Matches the header's label chips (GRE-432 lesson: same fill as
            // the ground means fill cannot be what separates them).
            .overlay(Capsule().stroke(palette.border.color, lineWidth: 1))
    }
}
