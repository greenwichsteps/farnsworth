import SwiftUI
import AppKit

/// The two ways to sign in: through Farnsworth's Google project, $12 a year with no setup, or through a Google
/// Cloud project of your own, free (decision-log 2026-12-11, "One build", then "No invitation codes; free until
/// verified"). The welcome screen's first step; the second is `OnboardingView` for the way chosen.
/// `SessionModel.welcome` says which step shows.
enum SignInWay: Equatable { case ours, own }

struct SignInWayView: View {
    @Environment(\.palette) private var palette
    /// What the relay said about selling the subscription, and this Mac's subscription: the paid card follows both
    /// (`paidCard(offer:state:)`).
    let offer: SubscriptionOffer
    let state: SubscriptionState
    let choose: (SignInWay) -> Void

    static let title = "How would you like to sign in?"
    // Founder, 2026-12-11: never "every feature" beside "no notifications"; name the two differences instead.
    static let subtitle = "The same app either way. The $12 version skips the Google Cloud setup and adds new mail notifications when Farnsworth is closed."
    static let waitlistTitle = "No invitation yet? Join the waitlist"
    static let waitlistURL = URL(string: "https://farnsworthsteps.com/#hero")!

    /// The paid card's points and what sits under them (`app/invitation-plan.md`, "Exact copy"). Until Google
    /// verifies Farnsworth our project lets in only invited accounts, the version is free for them, and Google
    /// signs them out once a week; the copy calls that time the closed beta and never names the review, which
    /// only the site's questions explain (founder, 2026-12-11). Once the subscription is offered, the trial is
    /// the card's second point.
    /// Continue is always enabled either way: Google, not the app, decides who gets in.
    struct PaidCard: Equatable {
        /// The big line under "Let us do it".
        var price = "$12 a year"
        let points: [String]
        /// Small and muted, under the points.
        let note: String?
        /// "No invitation yet? Join the waitlist", above Continue.
        let showsWaitlist: Bool
    }

    static let notificationsPoint = "New mail notifications even when Farnsworth is closed"

    /// Once on sale, the card follows this Mac (founder, 2026-12-12, "Price says Included"): a subscription is not
    /// asked for $12 again, a trial shows its days, and a used trial is not offered again. During the closed beta
    /// it is the beta's card whatever this Mac holds: only the founder and comps hold a subscription then, and
    /// Google's list and weekly sign-in apply to them too. Before the relay has ever answered (a first launch
    /// offline), only what is true either way.
    static func paidCard(offer: SubscriptionOffer, state: SubscriptionState) -> PaidCard {
        switch (offer, state) {
        case (.unknown, _):
            PaidCard(points: [notificationsPoint], note: nil, showsWaitlist: false)
        case (.closedBeta, _):
            PaidCard(points: [notificationsPoint, "Free during the closed beta, for people invited from the waitlist"],
                     note: "Until the beta ends, Google signs you out once a week.", showsWaitlist: true)
        case (.onSale, .subscribed):
            PaidCard(price: "Included", points: [notificationsPoint, "Part of this Mac's subscription"],
                     note: nil, showsWaitlist: false)
        case (.onSale, .trial(let daysLeft, _)):
            PaidCard(points: [notificationsPoint,
                              "Included in your free trial (\(daysLeft) \(daysLeft == 1 ? "day" : "days") left)"],
                     note: nil, showsWaitlist: false)
        case (.onSale, .none(let trialUsed)):
            PaidCard(points: [notificationsPoint,
                              trialUsed ? "One subscription covers up to 3 Macs" : "14 days free, no credit card needed"],
                     note: nil, showsWaitlist: false)
        }
    }

    var body: some View {
        SessionScaffold(spacing: Space.s5) {
            VStack(spacing: Space.s3) {
                SessionWordmark()
                Text(Self.title)
                    .font(DSFont.sans(FontSize.lg, weight: .semibold))
                    .foregroundStyle(palette.text.color)
                    .padding(.top, Space.s2)
                Text(Self.subtitle)
                    .font(DSFont.sans(FontSize.sm))
                    .foregroundStyle(palette.textMuted.color)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 500)
            }
            SignInWayCards(offer: offer, state: state, choose: choose)
                .frame(maxWidth: 560)
            SessionFooter()
        }
    }
}

/// The two ways' cards, side by side: the welcome screen's first step, and the Add Account sheet's (founder,
/// 2026-12-11, "Two steps, like welcome"), so the two cannot drift.
struct SignInWayCards: View {
    @Environment(\.palette) private var palette
    let offer: SubscriptionOffer
    let state: SubscriptionState
    let choose: (SignInWay) -> Void

    var body: some View {
        HStack(alignment: .top, spacing: Space.s4) {
            let paid = SignInWayView.paidCard(offer: offer, state: state)
            card(name: "Let us do it", price: paid.price, detail: "Sign in with Google. No setup.",
                 points: paid.points, note: paid.note) { oursAction(paid) }
            card(name: "Run it yourself", price: "Free",
                 detail: "Sign in through a Google Cloud project you make, one per Gmail account.",
                 points: ["Open source under the GPL",
                          "New mail notifications only while Farnsworth is open"]) { ownAction }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private func oursAction(_ paid: SignInWayView.PaidCard) -> some View {
        if paid.showsWaitlist {
            Link(SignInWayView.waitlistTitle, destination: SignInWayView.waitlistURL)
                .font(DSFont.sans(FontSize.xs))
                .foregroundStyle(palette.accent.color)
        }
        Button("Continue") { choose(.ours) }.buttonStyle(PrimaryButtonStyle())
    }

    @ViewBuilder private var ownAction: some View {
        Link(OwnClientStepView.setupGuideTitle, destination: OwnClientStepView.setupGuideURL)
            .font(DSFont.sans(FontSize.xs))
            .foregroundStyle(palette.accent.color)
        Button("Continue") { choose(.own) }.buttonStyle(PrimaryButtonStyle())
    }

    private func card<Action: View>(name: String, price: String, detail: String, points: [String],
                                    note: String? = nil, @ViewBuilder action: () -> Action) -> some View {
        VStack(alignment: .leading, spacing: Space.s3) {
            VStack(alignment: .leading, spacing: 2) {
                Text(name).font(DSFont.sans(FontSize.sm, weight: .medium)).foregroundStyle(palette.text.color)
                Text(price).font(DSFont.sans(FontSize.xl, weight: .semibold)).foregroundStyle(palette.text.color)
            }
            Text(detail)
                .font(DSFont.sans(FontSize.xs))
                .foregroundStyle(palette.textMuted.color)
                .fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: Space.s2) {
                ForEach(points, id: \.self) { point in
                    HStack(alignment: .firstTextBaseline, spacing: Space.s2) {
                        Circle().fill(palette.accent.color).frame(width: 5, height: 5).alignmentGuide(.firstTextBaseline) { $0.height + 1 }
                        Text(point)
                            .font(DSFont.sans(FontSize.xs))
                            .foregroundStyle(palette.text.color)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            if let note {
                Text(note)
                    .font(DSFont.sans(FontSize.xs))
                    .foregroundStyle(palette.textMuted.color)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: Space.s2)
            action()
        }
        .padding(Space.s4)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(RoundedRectangle(cornerRadius: Radius.md).fill(palette.surface.color))
        .overlay(RoundedRectangle(cornerRadius: Radius.md).strokeBorder(palette.border.color, lineWidth: 1))
    }
}

/// The lock line with the privacy page and the terms, under both welcome steps.
struct SessionFooter: View {
    @Environment(\.palette) private var palette

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "lock.fill").font(.system(size: 11)).accessibilityHidden(true)
            Text("Your mail and sign-in stay on this Mac.")
            Link("Privacy", destination: OnboardingView.privacyURL).foregroundStyle(palette.accent.color)
            Text("·").accessibilityHidden(true)
            Link("Terms", destination: OnboardingView.termsURL).foregroundStyle(palette.accent.color)
        }
        .font(DSFont.sans(FontSize.xs))
        .foregroundStyle(palette.textMuted.color)
    }
}
