import SwiftUI

/// The transient "what just happened" line, and the one button it can carry.
///
/// Slides up over the bottom of whichever column is hosting it and leaves again, rather than
/// occupying permanent chrome. A triage action moves the thread out of the current list, so without
/// this it simply vanishes and an accidental hotkey is indistinguishable from a glitch.
///
/// **It lives in its own file because it now has TWO homes.** The sidebar is where it belongs, and
/// where it has been since GRE-389 — but the sidebar auto-collapses below 760pt (`SidebarCollapsePolicy`)
/// and ⌃⌘S hides it outright, and the window's floor is 540. That cost nothing while the bar only ever
/// confirmed something; Undo Send put a real control on it, and a supported window size that silently
/// removes the only way to take a message back is not a supported window size. `RootView` therefore
/// puts it on the message list whenever the sidebar is not on screen.
///
/// Presented as an `overlay`, NOT a `safeAreaInset`: an overlay takes no space in the layout pass, so
/// the column never resizes as the bar comes and goes. It still needs its own opaque `.bar` material,
/// because it sits over live scrolling rows, and `.clipped()` keeps the slide inside the column's
/// bounds instead of drawing past its edge.
struct MailboxStatusBar: View {
    @Environment(\.palette) private var palette
    let coordinator: MailboxCoordinator
    /// How far the text (and its button, when one is present) sits from the column's leading edge.
    ///
    /// No default (A3, founder: "left aligned nearly all the way to the edge"): both homes used to
    /// share a flat `Space.s2` horizontal padding, which is how they ended up aligned with each other
    /// and with nothing else on screen. The two homes sit over two different columns with two different
    /// leading edges, so each call site now names its own answer -- `MailboxColumns.sidebarContentLeading`
    /// from the sidebar, `MailboxColumns.listContentLeading` from the message list -- both measured in
    /// `RowOverflowTests` against the real row content they sit above, rather than shared by convenience.
    let leadingInset: CGFloat

    var body: some View {
        ZStack(alignment: .bottom) {
            if let line = coordinator.statusLine {
                VStack(spacing: 0) {
                    Divider()
                    MailboxStatusBarContent(line: line, button: coordinator.statusButton, leadingInset: leadingInset)
                }
                .background(.bar)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        .clipped()
        // Informational by default, so it must never intercept a click meant for a row. It hit-tests
        // only while it is offering something to press: Undo Send, or Sign In for an expired account
        // (and Cancel while that sign-in waits on the browser). An empty frame does not hit-test, so
        // this is exactly the interval in which the button is on screen.
        .allowsHitTesting(coordinator.statusButton != nil)
        .animation(.easeInOut(duration: 0.22), value: coordinator.statusLine)
    }
}

/// The bar's line and its button: on one line, `Space.s6` tall, where they fit side by side; otherwise
/// the line wraps in full with the button under it, and the bar grows to hold them. Truncating cut
/// "Sign in again to <address>." to nothing in the sidebar, beside a button that never gives way
/// (founder, 2026-11-02). Taller is right for that line: it stays until the user acts on it.
struct MailboxStatusBarContent: View {
    /// The sidebar rows' size, the system's (founder, 2026-11-04: it was 12 pt under 13 pt rows).
    static let fontSize = NSFont.systemFontSize
    @Environment(\.palette) private var palette
    let line: String
    let button: StatusAction?
    let leadingInset: CGFloat

    var body: some View {
        if let button, button.prominent {
            prominentBody(button)
        } else if let button, button.isLine, line == button.message {
            lineLink(button)
        } else {
            regularBody
        }
    }

    /// Undo Send (GRE-549): the bar's usual size, made prominent by colour and weight (founder,
    /// 2026-11-03: the first, larger version was "way too large"): bold accent text with the undo
    /// arrow, centred, on an accent tint across the bar. Its own "Message sent." is said by the control
    /// itself; a fresher line (an archive while the hold runs) still shows, small, above it.
    private func prominentBody(_ button: StatusAction) -> some View {
        VStack(spacing: 0) {
            // A fresher line, or the count while several sends are held: the menu's control alone would
            // look exactly like one send's button.
            if line != button.message || !button.choices.isEmpty {
                text.lineLimit(2).multilineTextAlignment(.center).padding(.top, Space.s1)
            }
            if button.choices.isEmpty {
                Button { button.run() } label: { prominentLabel(button) }
                    .buttonStyle(.plain)
                    .foregroundStyle(palette.accent.color)
                    .accessibilityHint(button.message)
            } else {
                // Several sends held at once (founder, 2026-12-03): the same control opens a menu with
                // one item per held message, newest first, so each can be taken back on its own.
                Menu {
                    ForEach(Array(button.choices.enumerated()), id: \.offset) { _, choice in
                        Button(choice.title) { choice.run() }
                    }
                } label: { prominentLabel(button) }
                    .menuStyle(.button)
                    .buttonStyle(.plain)
                    .menuIndicator(.hidden)   // our own chevron, in the label: it draws in every render
                    .foregroundStyle(palette.accent.color)
                    .accessibilityHint(button.message)
            }
        }
        .padding(.horizontal, Space.s2)
        .frame(maxWidth: .infinity)
        .background(palette.accent.color.opacity(0.12))
    }

    private func prominentLabel(_ button: StatusAction) -> some View {
        HStack(spacing: Space.s1) {
            Label(button.title, systemImage: "arrow.uturn.backward.circle")
            if !button.choices.isEmpty { Image(systemName: "chevron.down").imageScale(.small) }
        }
            .font(.system(size: Self.fontSize, weight: .bold))
            .fixedSize()
            .frame(maxWidth: .infinity, minHeight: Space.s6)
            .contentShape(Rectangle())
    }

    /// Centred, as Apple Mail and another Mac mail app centre theirs (founder, 2026-11-04), the button beside the
    /// line or under it, and inset the same on both sides so the centre is the column's.
    private var regularBody: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: Space.s2) {
                text.lineLimit(1)
                if let button { action(button) }
            }
            .frame(minHeight: Space.s6)
            VStack(alignment: .center, spacing: Space.s1) {
                text.multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                if let button { action(button) }
            }
            .padding(.vertical, Space.s2)
        }
        .padding(.horizontal, leadingInset)
        .frame(maxWidth: .infinity, alignment: .center)
    }

    /// The line as a link (founder, 2026-11-24): accent text, wrapping in full and centred like the
    /// plain line, the whole of it clickable, with the pointing hand over it.
    private func lineLink(_ button: StatusAction) -> some View {
        Button { button.run() } label: {
            Text(line)
                .font(.system(size: Self.fontSize, weight: .medium))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, minHeight: Space.s6)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(palette.accent.color)
        .pointerStyle(.link)
        .accessibilityHint("Opens Google sign-in in your browser.")
        .padding(.horizontal, leadingInset)
        .padding(.vertical, Space.s1)
    }

    private var text: some View {
        Text(line)
            .font(.system(size: Self.fontSize))
            .foregroundStyle(palette.textMuted.color)
            .textSelection(.enabled)   // a sync or sign-in error can be copied (founder, 2026-11-03)
    }

    private func action(_ button: StatusAction) -> some View {
        Button(button.title) { button.run() }
            .buttonStyle(.plain)
            .font(.system(size: Self.fontSize, weight: .semibold))
            .foregroundStyle(palette.accent.color)
            .fixedSize()   // never truncate the button; the line wraps instead
    }
}
