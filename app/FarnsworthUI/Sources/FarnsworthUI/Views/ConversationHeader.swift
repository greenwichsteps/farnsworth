import SwiftUI

/// The conversation's subject, removable label chips and expand/collapse all (GRE-447 spec §9.6).
struct ConversationHeader: View {
    @Environment(\.palette) private var palette
    @Environment(\.colorScheme) private var colorScheme
    let subject: String
    let chips: [LabelChip]
    let allExpanded: Bool
    /// False for a message shown on its own (GRE-448 §8.3), which has no fold to expand.
    let showsExpandAll: Bool
    let onRemoveChip: (LabelChip) -> Void
    let onToggleAll: () -> Void

    /// `FontSize.lg`, 20pt, BOLD.
    ///
    /// It was `xl`, 28pt, which read as a banner: a founder screenshot on 2026-09-22 put us beside
    /// another Mac mail app and Apple Mail, and ours was about 1.6x that app's cap height. It went to 18 from a
    /// render of 28 / 20 / 18 / 16, then to 20 and bolder on the founder's call, which also puts it
    /// back ON the shared scale. Weight rather than size now carries the step up from the 16pt sender
    /// line beneath it.

    /// One line of the subject's font, as AppKit lays it out.
    static var firstLineHeight: CGFloat {
        let font = NSFont.systemFont(ofSize: FontSize.lg, weight: .bold)
        return ceil(font.ascender - font.descender + font.leading)
    }

    var body: some View {
        // Expand/Collapse All is the flow's last item, pinned to the right end of its last line (the chip
        // line, or a line of its own under a subject that fills its lines), so the subject keeps the
        // full width. Beside the subject it squeezed every subject line (founder, 2026-12-05).
        FlowLayout(spacing: Space.s2, lineSpacing: Space.s2, pinsLast: showsExpandAll) {
            Text(subject)
                .font(DSFont.sans(FontSize.lg, weight: .bold))
                .foregroundStyle(palette.text.color)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            ForEach(chips) { chip in chipView(chip) }
            if showsExpandAll {
                Button(action: onToggleAll) {
                    // Vertical expand and compress, not the diagonal arrows, which are the system full-screen
                    // glyph and read as "full screen" (founder live-verify, 2026-09-14).
                    Image(systemName: allExpanded ? "rectangle.compress.vertical" : "rectangle.expand.vertical")
                }
                .buttonStyle(IconButtonStyle(palette: palette))
                .help(allExpanded ? "Collapse All" : "Expand All")
                .accessibilityLabel(allExpanded ? "Collapse All" : "Expand All")
                // Keeps its 8pt pad (hover pill, click target) without claiming it as HEIGHT: at full
                // height the button was ~36pt beside a ~24pt line and pushed everything under it down by
                // the difference (founder, 2026-09-28). `MessageView.actions` does the same for the same
                // reason.
                .padding(.vertical, -Space.s2)
                .frame(height: Self.firstLineHeight)
            }
        }
    }

    /// The same treatment as the message list's membership chip (GRE-407, founder 2026-09-23): a tint
    /// of the surface with ink of the label's own hue. `LabelColor.chip` holds the rule.
    ///
    /// Inbox stays neutral, because it is a mailbox and Gmail gives it no colour. Colouring it would
    /// make a mailbox look like a label, which is the same rule the sidebar swatch follows.
    private func chipView(_ chip: LabelChip) -> some View {
        let drawn = LabelColor.parse(chip.colorHex)
            .map { LabelColor.chip($0, on: LabelColor.listGround(dark: colorScheme == .dark)) }
        return HStack(spacing: Space.s1) {
            Text(chip.name)
                .font(DSFont.sans(FontSize.sm))
                .foregroundStyle(drawn?.text.color ?? palette.text.color)
            Button { onRemoveChip(chip) } label: {
                Image(systemName: "xmark")
                    .font(DSFont.sans(FontSize.xs, weight: .semibold))
                    // Slightly quieter than the name, but the SAME ink: the muted palette token is
                    // computed against the pane, not against this tint, and can disappear on it.
                    .foregroundStyle(drawn.map { $0.text.color.opacity(0.75) } ?? palette.textMuted.color)
            }
            .buttonStyle(.plain)
            .help("Remove label")
            .accessibilityLabel("Remove label \(chip.name)")
        }
        .padding(.horizontal, Space.s2)
        .padding(.vertical, 3)
        .background(Capsule().fill(drawn?.fill.color ?? palette.surfaceRaised.color))
        // Only the neutral chip needs a stroke; a coloured one is a computed step off the ground.
        .overlay(Capsule().stroke(drawn == nil ? palette.border.color : .clear, lineWidth: 1))
    }
}
