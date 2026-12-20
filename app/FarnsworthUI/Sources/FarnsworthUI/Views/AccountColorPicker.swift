import SwiftUI

/// Settings > Accounts' Color row (GRE-208): None, then a swatch per palette color, the chosen one
/// ringed. Kept apart from `AccountDetailForm` so the pane gains one line.
struct AccountColorRow: View {
    let accountID: String
    let colors: AccountColors

    var body: some View {
        LabeledContent("Color") {
            AccountColorPicker(selection: colors.colors[accountID]) { colors.set($0, for: accountID) }
        }
    }
}

/// A fixed palette, not a color wheel, so every choice reads in both themes (`AccountColor`). None
/// comes first and is where every account starts (founder, 2026-11-26).
struct AccountColorPicker: View {
    let selection: AccountColor?
    let onPick: (AccountColor?) -> Void
    @Environment(\.colorScheme) private var colorScheme

    static let swatch: CGFloat = 16
    static let noneTitle = "None"

    var body: some View {
        HStack(spacing: 6) {
            swatch(nil, title: Self.noneTitle) {
                Circle()
                    .strokeBorder(Color.secondary, lineWidth: 1)
                    .overlay {
                        // A slash: the usual mark for "no color".
                        Path { p in
                            let inset = Self.swatch * 0.2
                            p.move(to: CGPoint(x: Self.swatch - inset, y: inset))
                            p.addLine(to: CGPoint(x: inset, y: Self.swatch - inset))
                        }
                        .stroke(Color.secondary, lineWidth: 1)
                    }
            }
            ForEach(AccountColor.allCases) { color in
                swatch(color, title: color.title) {
                    Circle().fill(color.color(dark: colorScheme == .dark))
                }
            }
        }
    }

    private func swatch<S: View>(_ color: AccountColor?, title: String, @ViewBuilder shape: () -> S) -> some View {
        Button { onPick(color) } label: {
            shape()
                .frame(width: Self.swatch, height: Self.swatch)
                .padding(3)
                .overlay {
                    if color == selection {
                        Circle().strokeBorder(Color.primary.opacity(0.6), lineWidth: 2)
                    }
                }
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(title)
        .accessibilityLabel(title)
        .accessibilityAddTraits(color == selection ? .isSelected : [])
    }
}
