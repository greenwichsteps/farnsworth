import SwiftUI

/// Shared chrome for the full-window session screens: onboarding, signing in, syncing, and the failed
/// card. Each of them previously repainted `palette.bg` and re-declared its own centring and padding —
/// and the one that forgot (`SigningInView`) rendered on an unpainted background. One container means a
/// new screen cannot forget.
struct SessionScaffold<Content: View>: View {
    @Environment(\.palette) private var palette
    var spacing: CGFloat = Space.s4
    /// The session SCREENS own the whole window and paint it. The same scaffold is reused inside the
    /// reading pane for "Select a conversation", which sits on a pane that has already painted itself,
    /// so there it must not paint again — it was covering the pane with `bg`.
    var paintsBackground: Bool = true
    @ViewBuilder var content: Content

    var body: some View {
        VStack(spacing: spacing) { content }
            .padding(Space.s6)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(paintsBackground ? palette.bg.color : Color.clear)
    }
}

/// The accent pill for the one action a session screen wants you to take. Was copy-pasted between
/// `OnboardingView` and `EmptyStateView`; defined once so they cannot drift. Also picks up the pressed
/// state those copies never had — `accentPress` existed in the palette and went unused here.
struct PrimaryButtonStyle: ButtonStyle {
    @Environment(\.palette) private var palette

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(DSFont.sans(FontSize.base, weight: .medium))
            .foregroundStyle(palette.onAccent.color)
            .padding(.horizontal, Space.s5)
            .padding(.vertical, Space.s3)
            .background(
                RoundedRectangle(cornerRadius: Radius.md)
                    .fill(configuration.isPressed ? palette.accentPress.color : palette.accent.color)
            )
            .contentShape(RoundedRectangle(cornerRadius: Radius.md))
    }
}

/// A de-emphasised action — currently only Cancel on the signing-in screen. Deliberately text-only:
/// backing out is a legitimate choice but not the one the screen is asking for, so it must not carry
/// the same weight as the primary action sitting beside it.
struct SecondaryButtonStyle: ButtonStyle {
    @Environment(\.palette) private var palette

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(DSFont.sans(FontSize.base))
            .foregroundStyle(configuration.isPressed ? palette.text.color : palette.textMuted.color)
            .padding(.horizontal, Space.s3)
            .padding(.vertical, Space.s2)
            .contentShape(Rectangle())
    }
}

extension View {
    /// The window's height floor: at least `height`, or the content's own minimum where that is larger.
    ///
    /// `.frame(minHeight:)` cannot say that: an outer frame REPLACES the content's minimum, so the ~480pt
    /// sign-in screen was squeezed into a 440pt window and lost its top and bottom margins (founder,
    /// 2026-11-09). A ZStack's minimum is the largest of its children's, so a clear spacer of the floor's
    /// height beside the content gives exactly "whichever is larger". Height only: the width floor stays a
    /// plain `minWidth` frame, which the sidebar's collapse depends on (GRE-428). `SessionScreenHeightTests`.
    public func windowHeightFloor(_ height: CGFloat) -> some View {
        ZStack {
            Color.clear.frame(width: 0, height: height)
            self
        }
    }
}
