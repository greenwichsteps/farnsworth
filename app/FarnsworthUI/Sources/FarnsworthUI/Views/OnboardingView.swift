import SwiftUI
import AppKit
import MailStore

struct OnboardingView: View {
    @Environment(\.palette) private var palette
    @Environment(\.colorScheme) private var scheme
    let signIn: (Set<GoogleService>, GoogleClientCredentials?) -> Void
    let ownClient: OwnClientStepModel
    /// The way chosen on the first step (`SignInWayView`), the account's own when it signs in again, or the only
    /// one in a build with no client of ours (`SessionModel.welcome`): `.ours` shows no client step, `.own` shows
    /// it open (the session turns it on) with no way back to ours inside it (Back does that, where there is one).
    /// nil is the single screen with both, for a sign-in whose way cannot be known.
    let way: SignInWay?
    /// Back to the choice; nil shows no Back (there was no choice to make).
    let back: (() -> Void)?
    /// Someone whose mail is already here (`SessionModel.returning`): the screen says so, since it is
    /// otherwise the one a new install shows.
    let returning: SessionModel.Returning?
    @State private var services: Set<GoogleService>
    @State private var mac = MacContactsSetting()

    /// `initial` is `SessionModel.onboardingServices`: all on for a new install, the account's own
    /// switches when signing in again (GRE-383). `ownClient` is the client step
    /// (`app/own-client-design.md`), always shown in a build with no client of ours.
    init(initial: Set<GoogleService>, ownClient: OwnClientStepModel, way: SignInWay? = nil,
         back: (() -> Void)? = nil, returning: SessionModel.Returning? = nil,
         signIn: @escaping (Set<GoogleService>, GoogleClientCredentials?) -> Void) {
        self.signIn = signIn
        self.ownClient = ownClient
        self.way = way
        self.back = back
        self.returning = returning
        _services = State(initialValue: initial)
    }

    var body: some View {
        SessionScaffold(spacing: Space.s5) {
            if let back {
                HStack {
                    Button(action: back) { Label("Back", systemImage: "chevron.left") }
                        .buttonStyle(.link)
                        .font(DSFont.sans(FontSize.sm))
                    Spacer()
                }
                .frame(maxWidth: 400)
            }
            VStack(spacing: Space.s3) {
                SessionWordmark()
                Text("Sign in with your Google account")
                    .font(DSFont.sans(FontSize.lg, weight: .semibold))
                    .foregroundStyle(palette.text.color)
                    .padding(.top, Space.s2)
                if let returning {
                    Text(Self.returningLine(returning))
                        .font(DSFont.sans(FontSize.sm))
                        .foregroundStyle(palette.text.color)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: 400)
                }
                Text("Choose what Farnsworth can use.")
                    .font(DSFont.sans(FontSize.sm))
                    .foregroundStyle(palette.textMuted.color)
            }
            ServiceChoicesView(services: $services, mac: mac).frame(maxWidth: 400)
            if way != .ours {
                OwnClientStepView(step: ownClient, showsBuiltInLink: way == nil).frame(maxWidth: 400)
            }
            VStack(spacing: Space.s4) {
                Text(ServiceCopy.gmailBoxes)
                    .font(DSFont.sans(FontSize.xs))
                    .foregroundStyle(palette.textMuted.color)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 400)
                googleButton
                SessionFooter()
            }
            .padding(.top, Space.s1)
        }
    }

    static func returningLine(_ returning: SessionModel.Returning) -> String {
        switch returning {
        case .account(let address): "Sign in again as \(address).\nYour mail is still on this Mac."
        case .several: "Sign in again with one of your accounts.\nYour mail is still on this Mac."
        }
    }

    static let privacyURL = URL(string: "https://farnsworthsteps.com/privacy/")!
    /// The terms of service. Linked beside Privacy so that someone who only uses the free app has seen where
    /// they are; a subscriber also agrees to them at Checkout.
    static let termsURL = URL(string: "https://farnsworthsteps.com/terms/")!

    /// Google's own "Sign in with Google" button, light or dark, from Google's sign-in branding kit
    /// (`signin-assets.zip`, iOS pill with text, @3x: 188 x 44pt). Used as an image so it stays exactly
    /// within Google's branding rules, which the OAuth verification review can check (GRE-211); the
    /// purple pill it replaces did not follow them (founder, 2026-11-09).
    private var googleButton: some View {
        Button {
            // Nothing opens Google until the client step, when on, checks out; it says why under itself.
            switch ownClient.choice() {
            case .builtIn?: signIn(services, nil)
            case .own(let client)?: signIn(services, client)
            case nil: break
            }
        } label: {
            if let image = Self.load(scheme == .dark ? "google-signin-dark" : "google-signin-light") {
                Image(nsImage: image).resizable().scaledToFit().frame(height: 44)
            } else {
                Text("Sign in with Google")
            }
        }
        .buttonStyle(.plain)
        // Greyed until the client step, when on, is filled in. Google's button is an image, so it does not
        // dim itself the way a system button does.
        .disabled(!ownClient.isReady)
        .opacity(ownClient.isReady ? 1 : 0.4)
        .accessibilityLabel("Sign in with Google")
    }

    static func load(_ name: String) -> NSImage? {
        guard let url = Bundle.module.url(forResource: name, withExtension: "png") else { return nil }
        return NSImage(contentsOf: url)
    }
}

/// The wordmark over both welcome steps.
struct SessionWordmark: View {
    @Environment(\.palette) private var palette
    @Environment(\.colorScheme) private var scheme

    /// The real GRE-222 wordmark (outlined paths, rasterized into the package: a SwiftUI `Image`
    /// cannot draw an SVG, and the GT America desktop face it was cut from is not in this repo).
    ///
    /// Loaded by URL rather than `Image(name:bundle:)`: that initialiser resolves names through an
    /// ASSET CATALOG, so against loose bundle files it silently finds nothing and SwiftUI renders
    /// nothing at all, which shipped a blank onboarding screen once already.
    /// Falls back to the wordmark set as text, so a missing asset degrades visibly instead of vanishing.
    var body: some View {
        // Fixed-theme variants: the theme-aware `wordmark.svg` switches via a CSS media query, which
        // does not survive rasterization, so the switch happens here.
        if let image = OnboardingView.load(scheme == .dark ? "wordmark-dark" : "wordmark-light") {
            Image(nsImage: image)
                .resizable()
                .scaledToFit()
                .frame(height: 22)
                .accessibilityLabel("Farnsworth")
        } else {
            Text("Farnsworth")
                .font(DSFont.sans(FontSize.xxl, weight: .semibold))
                .foregroundStyle(palette.text.color)
        }
    }
}
