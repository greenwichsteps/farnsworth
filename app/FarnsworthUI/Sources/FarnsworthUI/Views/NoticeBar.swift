import SwiftUI

/// The bars under an open message's header (mailing list, remote images), drawn the way Apple Mail draws
/// its mailing-list bar (founder, 2026-11-10): a soft filled strip, the icon in the accent colour, the
/// line in regular weight, actions as tinted capsules at the trailing end, and an optional close button.
/// Text is 11pt, Apple Mail's size, not the 13pt body size (founder, 2026-11-28: the bars read too large
/// beside Apple Mail's, and at 13pt the actions wrapped under the line in an ordinary pane).
///
/// One row while it fits; at a narrow pane the actions drop under the text, indented to it, rather
/// than squeezing the line (the pane can be 320 pt wide).
struct NoticeBar<Label: View, Actions: View>: View {
    @Environment(\.palette) private var palette
    let systemImage: String
    var onClose: (() -> Void)? = nil
    @ViewBuilder let label: () -> Label
    @ViewBuilder let actions: () -> Actions

    init(systemImage: String, onClose: (() -> Void)? = nil, @ViewBuilder label: @escaping () -> Label,
         @ViewBuilder actions: @escaping () -> Actions) {
        self.systemImage = systemImage; self.onClose = onClose; self.label = label; self.actions = actions
    }

    private static var iconWidth: CGFloat { 16 }
    /// How far the 22 pt close button reaches past an 11 pt line, above and below.
    private static var closeOverhang: CGFloat { 4 }
    /// The bars' text size, line and actions alike (Apple Mail's).
    static var textSize: CGFloat { 11 }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: Space.s2) {
                icon
                line.fixedSize()
                Spacer(minLength: Space.s3)
                HStack(spacing: Space.s2) { actions() }.fixedSize()
                close
            }
            VStack(alignment: .leading, spacing: Space.s2) {
                HStack(alignment: .firstTextBaseline, spacing: Space.s2) {
                    icon
                    line.fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    // Drawn at full size but laid out no taller than the text, so a bar with a close
                    // button keeps the same gap above its actions as one without (founder, 2026-11-28).
                    close.padding(.vertical, -Self.closeOverhang)
                }
                FlowLayout(spacing: Space.s2, lineSpacing: Space.s2) { actions() }
                    .padding(.leading, Self.iconWidth + Space.s2)
            }
        }
        .padding(.leading, Space.s3)
        .padding(.trailing, Space.s2)
        .padding(.vertical, Space.s2)
        .frame(maxWidth: .infinity, minHeight: 34, alignment: .leading)
        // A fill of its own, never `surfaceRaised`: in light mode that is the pane's own colour (GRE-432
        // lesson 1). `hover` is a few percent of the text colour, so it reads as a strip in both themes.
        .background(RoundedRectangle(cornerRadius: Radius.md, style: .continuous).fill(palette.hover.color))
        .accessibilityElement(children: .contain)
    }

    private var icon: some View {
        Image(systemName: systemImage)
            .font(.system(size: 13, weight: .regular))
            .foregroundStyle(palette.accent.color)
            .frame(width: Self.iconWidth)
            .accessibilityHidden(true)
    }

    private var line: some View { label() }

    @ViewBuilder private var close: some View {
        if let onClose {
            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(palette.textMuted.color)
                    .frame(width: 22, height: 22)
                    .background(Circle().fill(palette.hover.color))
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .help("Hide")
            .accessibilityLabel("Hide")
        }
    }
}

extension NoticeBar where Label == NoticeBarText {
    /// The usual bar: one line of text.
    init(systemImage: String, text: String, onClose: (() -> Void)? = nil, @ViewBuilder actions: @escaping () -> Actions) {
        self.init(systemImage: systemImage, onClose: onClose, label: { NoticeBarText(text: text) }, actions: actions)
    }
}

/// A bar's line: regular weight, in the text colour (founder, 2026-11-28; it was semibold).
struct NoticeBarText: View {
    @Environment(\.palette) private var palette
    let text: String

    var body: some View {
        Text(text)
            .font(DSFont.sans(NoticeBar<EmptyView, EmptyView>.textSize))
            .foregroundStyle(palette.text.color)
    }
}

/// A bar's action: accent text on an accent-tinted capsule, as Apple Mail's Unsubscribe.
struct NoticeBarButtonStyle: ButtonStyle {
    @Environment(\.palette) private var palette

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(DSFont.sans(NoticeBar<EmptyView, EmptyView>.textSize, weight: .semibold))
            .lineLimit(1)
            .foregroundStyle(configuration.isPressed ? palette.accentPress.color : palette.accent.color)
            .padding(.horizontal, Space.s3)
            .frame(height: 22)
            .background(Capsule().fill(palette.accentTint.color.opacity(configuration.isPressed ? 1.6 : 1)))
            .contentShape(Capsule())
    }
}
