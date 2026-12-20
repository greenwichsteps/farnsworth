import AppKit
import SwiftUI
import MailStore

/// The trial panel (subscription plan, Task 12; redesigned 2026-12-10, founder):
/// it fills the reading pane with one centered card that offers the 14-day trial, or, once the trial was used,
/// the subscription. It shows on the empty pane AND every conversation opens to it, until its X is clicked; the X
/// hides it for that screen only (view state, never saved). It exists only where a subscription can matter: a
/// build with our Google client and at least one account signed in through it (an account on its own client
/// cannot notify while quit).
///
/// It was a one-line strip above the conversation with three equal text links and a bell, which read as a status
/// message. The card gives one obvious action (a pill
/// button), says what the trial is for, and sets the sign-in path apart beneath it.
@MainActor
enum SubscriptionCard {
    static let trialTitle = "Try Farnsworth free for 14 days"
    static let trialBody = "No credit card needed."
    static let subscribeTitle = "Subscribe to Farnsworth"
    static let subscribeBody = "One subscription works on up to 3 devices."
    static let startTrial = SubscriptionSettingsPane.startTrial
    static let subscribe = SubscriptionSettingsPane.subscribe
    static let alreadySubscribed = SubscriptionSettingsPane.alreadySubscribed
    static let signIn = SubscriptionSettingsPane.signInButton
    static let closeHelp = "Hide until you open another conversation"

    /// The card's widest; a wider pane leaves more paper around it.
    static let cardMaxWidth: CGFloat = 440
    /// The room kept between the card and the pane's edges.
    static let margin: CGFloat = Space.s4
    static let iconSize: CGFloat = 64

    /// Pure: the relay offers the subscription, no entitlement, a client of ours in the build, an account on it, and not closed on this screen.
    static func isShown(state: SubscriptionState, hasBuiltInClient: Bool, anyAccountOnOurClient: Bool,
                        offered: Bool, dismissedFor: MailTarget??, current: MailTarget?) -> Bool {
        guard case .none = state, hasBuiltInClient, anyAccountOnOurClient, offered else { return false }
        if let closedOn = dismissedFor, closedOn == current { return false }
        return true
    }

    /// macOS keeps Settings on its last tab, so the panel says which one it wants before opening it.
    static func pointSettingsAtSubscription(_ navigation: SettingsNavigation) { navigation.show(.subscription) }

    /// The whole pane: the pane's own color, edge to edge, with the card centered. Opaque and hit-testable
    /// everywhere, so nothing of the pane shows or takes a click around the card.
    struct Panel: View {
        let trialUsed: Bool
        /// Shown under the button when the last action could not reach Farnsworth's server.
        let failureLine: String?
        /// The app icon unless given one (a test process has no app icon of its own).
        var icon: NSImage? = nil
        let onPrimary: () -> Void
        let onSignIn: () -> Void
        let onDismiss: () -> Void

        var body: some View {
            Card(trialUsed: trialUsed, failureLine: failureLine, icon: icon,
                 onPrimary: onPrimary, onSignIn: onSignIn, onDismiss: onDismiss)
                .frame(maxWidth: SubscriptionCard.cardMaxWidth)
                .padding(SubscriptionCard.margin)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color(nsColor: .windowBackgroundColor))
                // The card's shadow stops at the pane: at the narrowest pane it would reach the list beside it.
                .clipped()
                .contentShape(Rectangle())
        }
    }

    /// The card itself, with nothing to read from the model, so a test can render it at any width.
    struct Card: View {
        @Environment(\.palette) private var palette
        @Environment(\.colorScheme) private var scheme
        let trialUsed: Bool
        let failureLine: String?
        var icon: NSImage? = nil
        let onPrimary: () -> Void
        let onSignIn: () -> Void
        let onDismiss: () -> Void

        var body: some View {
            VStack(spacing: 0) {
                Image(nsImage: icon ?? NSImage(named: NSImage.applicationIconName) ?? NSImage())
                    .resizable()
                    .interpolation(.high)
                    .frame(width: SubscriptionCard.iconSize, height: SubscriptionCard.iconSize)
                    .accessibilityHidden(true)
                Text(trialUsed ? SubscriptionCard.subscribeTitle : SubscriptionCard.trialTitle)
                    .font(DSFont.sans(FontSize.lg, weight: .bold))
                    .foregroundStyle(palette.text.color)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, Space.s4)
                Text(trialUsed ? SubscriptionCard.subscribeBody : SubscriptionCard.trialBody)
                    .font(DSFont.sans(FontSize.sm))
                    .foregroundStyle(palette.textMuted.color)
                    .multilineTextAlignment(.center)
                    .lineSpacing(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, Space.s2)
                // The one action. The same fills as Settings > Subscription's primary button: the accent in light,
                // the darker indigo in dark, where white on the dark accent is too faint.
                Button(action: onPrimary) {
                    Text(trialUsed ? SubscriptionCard.subscribe : SubscriptionCard.startTrial)
                        .font(DSFont.sans(FontSize.sm, weight: .semibold))
                        .frame(maxWidth: 240)
                        .padding(.vertical, 3)
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
                .controlSize(.large)
                .tint(SubscriptionSettingsPane.primaryFill(dark: scheme == .dark).color)
                .padding(.top, Space.s5)
                if let failureLine {
                    Text(failureLine)
                        .font(DSFont.sans(FontSize.xs))
                        .foregroundStyle(palette.textMuted.color)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, Space.s2)
                }
                // Set apart from the action: it is for someone who already subscribes.
                VStack(spacing: 2) {
                    Text(SubscriptionCard.alreadySubscribed)
                        .foregroundStyle(palette.textMuted.color)
                    Button(SubscriptionCard.signIn, action: onSignIn)
                        .buttonStyle(.plain)
                        .foregroundStyle(palette.accent.color)
                }
                .font(DSFont.sans(FontSize.sm))
                .padding(.top, Space.s5)
            }
            .padding(.horizontal, Space.s5)
            .padding(.top, Space.s6)
            .padding(.bottom, Space.s5)
            .frame(maxWidth: .infinity)
            .background(RoundedRectangle(cornerRadius: Radius.lg, style: .continuous).fill(palette.surface.color))
            .overlay(RoundedRectangle(cornerRadius: Radius.lg, style: .continuous)
                .strokeBorder(palette.border.color, lineWidth: 1))
            .shadow(color: .black.opacity(scheme == .dark ? 0.35 : 0.07), radius: 14, y: 4)
            .overlay(alignment: .topTrailing) {
                Button(action: onDismiss) {
                    // Muted: the card's one strong mark is the button.
                    Image(systemName: "xmark").font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(palette.textMuted.color)
                }
                .buttonStyle(IconButtonStyle(palette: palette))
                .help(SubscriptionCard.closeHelp)
                .accessibilityLabel("Close")
                .padding(Space.s2)
            }
        }
    }
}

/// The reading pane's content, or the trial panel in its place while it is shown. In place of, not over: an
/// overlay above the email's web view could still pass it clicks, scrolls and the text cursor.
struct SubscriptionGate<Content: View>: View {
    let coordinator: MailboxCoordinator
    @ViewBuilder let content: Content
    @Environment(SubscriptionModel.self) private var subscription: SubscriptionModel?
    @Environment(\.openSettings) private var openSettings
    /// The screen it was closed on: nil is "not closed", `.some(nil)` is "closed on the empty pane".
    @State private var dismissedFor: MailTarget??
    @State private var anyOnOurClient = false
    @State private var subscribeFailed = false

    init(coordinator: MailboxCoordinator, @ViewBuilder content: () -> Content) {
        self.coordinator = coordinator
        self.content = content()
    }

    /// Whether the panel covers the pane right now. One computation, used for both the view and what the
    /// coordinator is told (a conversation behind the panel is not marked read until it closes).
    private var covers: Bool {
        guard let subscription else { return false }
        return SubscriptionCard.isShown(state: subscription.state, hasBuiltInClient: coordinator.hasBuiltInClient,
                                        anyAccountOnOurClient: anyOnOurClient, offered: subscription.offered,
                                        dismissedFor: dismissedFor,
                                        current: coordinator.selectedTarget)
    }

    var body: some View {
        Group {
            if let subscription, covers {
                SubscriptionCard.Panel(
                    trialUsed: trialUsed(subscription),
                    failureLine: SubscriptionSettingsPane.lineUnderButtons(
                        notice: subscription.subscribeNotice, failed: subscribeFailed || subscription.lastActionFailed),
                    onPrimary: { primary(subscription) },
                    onSignIn: { SubscriptionCard.pointSettingsAtSubscription(SettingsNavigation.shared); openSettings() },
                    onDismiss: { dismissedFor = .some(coordinator.selectedTarget) })
            } else {
                content
            }
        }
        .task(id: coordinator.accountsRevision) { anyOnOurClient = await coordinator.anyAccountOnOurClient() }
        .onChange(of: covers, initial: true) { _, now in Task { await coordinator.readingPaneCoverChanged(now) } }
    }

    private func trialUsed(_ model: SubscriptionModel) -> Bool {
        if case .none(let used) = model.state { return used }
        return false
    }

    private func primary(_ model: SubscriptionModel) {
        Task {
            if trialUsed(model) {
                if let url = await model.subscribeURL() {
                    subscribeFailed = false
                    NSWorkspace.shared.open(url)
                } else {
                    subscribeFailed = true
                }
            } else {
                await model.startTrial()
            }
        }
    }
}
