import SwiftUI

public struct EmptyStateView: View {
    @Environment(\.palette) private var palette
    let message: String
    /// When set, a "Try Again" button is shown (GRE-270: the `.failed` session card is retryable rather
    /// than a dead end). Optional so the other call sites — "Select a conversation", the startup error —
    /// stay button-less.
    let retry: (() -> Void)?
    /// The button's title, when there is one. "Try Again" for the retryable session card; Show Anyway
    /// when every account is paused by a Focus (GRE-635).
    let actionTitle: String
    let systemImage: String
    /// False inside the reading pane, which paints its own surface — see `SessionScaffold`.
    let paintsBackground: Bool
    public init(message: String, systemImage: String = "tray", actionTitle: String = "Try Again",
                paintsBackground: Bool = true, retry: (() -> Void)? = nil) {
        self.message = message
        self.systemImage = systemImage
        self.actionTitle = actionTitle
        self.retry = retry
        self.paintsBackground = paintsBackground
    }

    public var body: some View {
        SessionScaffold(paintsBackground: paintsBackground) {
            Image(systemName: systemImage)
                .font(.system(size: FontSize.xxl))
                .foregroundStyle(palette.textMuted.color)
                // Decoration: the message below says it all, and VoiceOver would otherwise stop on an
                // unnamed image (2026-11-10 review).
                .accessibilityHidden(true)
            Text(message)
                .font(DSFont.sans(FontSize.base))
                .foregroundStyle(palette.text.color)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 420)
            if let retry {
                Button(actionTitle, action: retry)
                    .buttonStyle(PrimaryButtonStyle())
                    .padding(.top, Space.s2)
            }
        }
    }
}
