import SwiftUI
import MailStore

public struct SessionRootView: View {
    @Environment(\.colorScheme) private var scheme
    /// The welcome screen's paid card and the signing-in screen's refusal follow it. Nil in a
    /// build with no client of ours, which has no subscription.
    @Environment(SubscriptionModel.self) private var subscription: SubscriptionModel?
    private let session: SessionModel
    public init(session: SessionModel) { self.session = session }

    public var body: some View {
        Group {
            switch session.phase {
            // `.checking` is a token refresh against Google's endpoint, so it is NOT instant offline —
            // but it resolves on its own and there is nothing for the user to do, so an unlabelled
            // spinner is acceptable. It goes through `SessionScaffold` so it at least paints the app
            // background. `.signingIn` is different in kind: it waits on a BROWSER and can never
            // complete by itself if the user closes the tab, so it needs a label and a way out (GRE-270).
            case .checking:
                SessionScaffold { ProgressView() }
            case .signingIn:
                SigningInView(showsRefusal: SigningInView.showsRefusal(throughOurs: session.signsInThroughOurs,
                                                                       offered: offered),
                              runItYourself: { session.runItYourselfInstead() }) { session.cancelSignIn() }
            case .signedOut:
                welcome
            case .syncing:
                SyncingView(progress: session.syncProgress)
            case .ready(let coordinator):
                RootView(coordinator: coordinator)
            case .failed(let message):
                EmptyStateView(message: message) { Task { await session.retry() } }
            }
        }
        .environment(\.palette, scheme == .dark ? .dark : .light)
        .task { await session.start() }
    }

    /// What the relay last said, kept across launches; false before it ever answered, so nothing is offered that
    /// the server did not offer.
    private var offered: Bool { subscription?.offered ?? false }

    /// The welcome screen (`app/invitation-design.md`): the choice of two ways, or one way's sign-in.
    @ViewBuilder private var welcome: some View {
        switch session.welcome {
        case .choice:
            SignInWayView(offer: subscription?.offer ?? .unknown, state: subscription?.state ?? .none(trialUsed: false)) {
                session.chooseWay($0)
            }
            .task { await subscription?.refreshUntilAnswered() }
        case .signIn(let way, let back):
            OnboardingView(initial: session.onboardingServices, ownClient: session.ownClientStep, way: way,
                           back: back == nil ? nil : { session.goBack() }, returning: session.returning) { services, client in
                Task { await session.signIn(services: services, client: client) }
            }
        }
    }
}
