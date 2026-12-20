import SwiftUI

/// Shown while the browser holds the OAuth consent screen (GRE-270).
///
/// Replaces a bare `ProgressView()`, which had two problems: it never said what it was waiting for, and
/// it had no exit. Closing the consent tab sends nothing back to the loopback listener, so the flow
/// never completed and force-quit was the only way out (founder live-verify, 2026-09-09).
struct SigningInView: View {
    /// "Google says Access blocked?" under Cancel, which opens the refusal (`showsRefusal(throughOurs:offered:)`).
    let showsRefusal: Bool
    /// "Run it yourself instead": cancels this sign-in and opens the free way's.
    let runItYourself: () -> Void
    let onCancel: () -> Void
    private let revealed: Bool

    /// `revealed` opens the refusal from the start, for a picture of it.
    init(showsRefusal: Bool = false, revealed: Bool = false, runItYourself: @escaping () -> Void = {},
         onCancel: @escaping () -> Void) {
        self.showsRefusal = showsRefusal
        self.runItYourself = runItYourself
        self.onCancel = onCancel
        self.revealed = revealed
    }

    /// Until Google verifies Farnsworth, our project signs in only the accounts on its test-user list, and Google
    /// turns anyone else away on its own page ("Access blocked"), which may never come back here
    /// (`app/invitation-design.md`, Live checks). So this screen offers the explanation instead of waiting for
    /// one. A sign-in through the person's own client has no such list, and once the subscription is offered
    /// (Google verified Farnsworth) neither has ours. A cancel on Google's page still ends as "Sign-in was
    /// canceled.", as before.
    static func showsRefusal(throughOurs: Bool, offered: Bool) -> Bool { throughOurs && !offered }

    static let refusalPrompt = "Google says Access blocked?"
    // Founder's wording, 2026-12-11.
    static let refusal = "We couldn't find this Google account on the invite list. The paid version of Farnsworth is currently open only to accounts invited from the waitlist."
    static let waitlistTitle = "Join the waitlist"
    static let waitlistURL = SignInWayView.waitlistURL
    static let runItYourselfTitle = "Run it yourself instead"

    var body: some View {
        SessionScaffold {
            SigningInContent(showsRefusal: showsRefusal, revealed: revealed, runItYourself: runItYourself,
                             onCancel: onCancel)
        }
    }
}

/// The signing-in screen without its window: the welcome screen's, and the Add Account sheet's wait for Google
/// (founder, 2026-12-11: the sheet used to close on Continue to Google, leaving nothing on screen).
struct SigningInContent: View {
    @Environment(\.palette) private var palette
    let showsRefusal: Bool
    let runItYourself: () -> Void
    /// nil: no Cancel here, for the Add Account sheet, whose buttons sit in its own row as on its other steps.
    let onCancel: (() -> Void)?
    @State private var revealed: Bool

    init(showsRefusal: Bool, revealed: Bool = false, runItYourself: @escaping () -> Void,
         onCancel: (() -> Void)?) {
        self.showsRefusal = showsRefusal
        self.runItYourself = runItYourself
        self.onCancel = onCancel
        _revealed = State(initialValue: revealed)
    }

    var body: some View {
        VStack(spacing: Space.s4) {
            ProgressView()
            Text("Waiting for your browser")
                .font(DSFont.sans(FontSize.base, weight: .medium))
                .foregroundStyle(palette.text.color)
            Text("Finish signing in with Google, then come back here.")
                .font(DSFont.sans(FontSize.sm))
                .foregroundStyle(palette.textMuted.color)
                .multilineTextAlignment(.center)
            if let onCancel {
                Button("Cancel", action: onCancel)
                    .buttonStyle(SecondaryButtonStyle())
                    .padding(.top, Space.s2)
            }
            if showsRefusal {
                if revealed {
                    refusalCard.padding(.top, Space.s3)
                } else {
                    Button(SigningInView.refusalPrompt) { revealed = true }
                        .buttonStyle(.link)
                        .font(DSFont.sans(FontSize.sm))
                        .padding(.top, Space.s3)
                }
            }
        }
    }

    private var refusalCard: some View {
        VStack(alignment: .leading, spacing: Space.s3) {
            Text(SigningInView.refusal)
                .font(DSFont.sans(FontSize.sm))
                .foregroundStyle(palette.text.color)
                .fixedSize(horizontal: false, vertical: true)
            HStack(alignment: .center) {
                Link(SigningInView.waitlistTitle, destination: SigningInView.waitlistURL)
                    .font(DSFont.sans(FontSize.sm))
                    .foregroundStyle(palette.accent.color)
                Spacer(minLength: Space.s3)
                Button(SigningInView.runItYourselfTitle, action: runItYourself)
                    .buttonStyle(PrimaryButtonStyle())
            }
        }
        .padding(Space.s4)
        .frame(maxWidth: 420)
        .background(RoundedRectangle(cornerRadius: Radius.md).fill(palette.surface.color))
        .overlay(RoundedRectangle(cornerRadius: Radius.md).strokeBorder(palette.border.color, lineWidth: 1))
    }
}
