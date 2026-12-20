import SwiftUI
import AppKit

/// Messages folded out of a long thread, shown as a count on a double rule (GRE-447 spec §6, §9.3).
struct FoldRow: View {
    @Environment(\.palette) private var palette
    let count: Int
    let onReveal: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: onReveal) {
            ZStack {
                VStack(spacing: 3) {
                    Rectangle().fill(palette.border.color).frame(height: 1)
                    Rectangle().fill(palette.border.color).frame(height: 1)
                }
                Text("\(count)")
                    .font(DSFont.sans(FontSize.sm))
                    .foregroundStyle(palette.textMuted.color)
                    .frame(width: 32, height: 32)
                    // Filled with the pane ground so the circle masks the rules behind it. `hover` is
                    // translucent, so it is layered over the ground rather than replacing it; alone it
                    // would let the rules show through on hover.
                    .background(Circle().fill(Color(nsColor: .windowBackgroundColor))
                        .overlay(Circle().fill(hovering ? palette.hover.color : .clear)))
                    .overlay(Circle().stroke(palette.border.color, lineWidth: 1))
            }
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityLabel("Show \(count) more messages")
        .padding(.vertical, Space.s1)
    }
}
