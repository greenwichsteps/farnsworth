import AppKit
import SwiftUI

/// What the Subscription pane reads and does. `SubscriptionModel` is the live one; a test passes a fake.
@MainActor
protocol SubscriptionPaneModel: AnyObject {
    var state: SubscriptionState { get }
    /// When a paid subscription is paid through, from the relay; nil for an older relay (the pane then shows
    /// the entitlement's `through`, which runs 3 days past it).
    var paidThrough: Date? { get }
    var macs: [MacEntry] { get }
    var thisMacHandle: String? { get }
    var signInStep: SubscriptionModel.SignInStep { get }
    var lastActionFailed: Bool { get }
    /// Said under the buttons after Subscribe found this Mac already subscribed; nil otherwise.
    var subscribeNotice: String? { get }
    /// What the relay said about selling the subscription; anything but on sale hides the trial and Subscribe.
    var offer: SubscriptionOffer { get }
    /// Asks the relay again while it has never answered, for as long as the pane is open.
    func refreshUntilAnswered() async
    func startTrial() async
    func requestSignIn(email: String) async
    func enterCode(_ code: String) async
    func removeMac(_ handle: String) async
    func cancelSignIn()
    func chooseSubscription(_ handle: String) async
    func subscribeURL() async -> URL?
    func manageURL() async -> URL?
}

extension SubscriptionModel: SubscriptionPaneModel {}

/// Settings > Subscription (subscription plan, Task 11; redesigned 2026-12-09 to the founder's mockup): a trial
/// or a subscription for notifications while Farnsworth is quit, and nothing else; the rest of the app is free
/// whatever this says. A native Settings form like the other tabs; the brand comes from three things only: the
/// app icon in the header card, the palette's accent (the status pill and the primary button), and the pill.
/// Follows the Settings rules (`SettingsView`'s header): a description sits under its own name, never in a footer.
struct SubscriptionSettingsPane: View {
    /// 380, unchanged by the 2026-12-09 redesign: the tallest state (trial used, with the could-not-reach line)
    /// renders to about 343 pt, the which-subscription prompt with three options to about 322.
    /// `SubscriptionSettingsGalleryRender.testEveryStateFitsItsTab` measures every state. A sign-in prompt on a
    /// Mac already subscribed (its Macs list too) can run past it, and the form then scrolls, as before.
    static let height: CGFloat = 380
    static let iconSize: CGFloat = 56
    /// The trial's length, for the progress bar under the trial's line.
    static let trialDays = 14
    /// The relay's cap on Macs per subscription.
    static let macLimit = 3

    // MARK: Copy

    static let farnsworth = "Farnsworth"
    /// Nothing yet, with the trial unused: the header card's line.
    /// Before the relay has ever answered on this Mac (a first launch offline): nothing to sell or claim yet.
    static let unreachedLine = "Couldn't reach Farnsworth's server. Check your connection."
    static let freeInBetaTitle = "Free during the closed beta"
    static let freeInBetaLine = "The $12 version is free during the closed beta. Until the beta ends, Google signs you out once a week."
    static let noneLine = "Notifications while closed, on up to 3 Macs. $12 a year."
    /// Nothing yet, the trial used: the header card's line. The price moves onto the Subscribe button.
    static let trialEndedLine = "Your free trial has ended."
    static let startTrial = "Start 14-day Trial"
    /// Subscribe beside Start 14-day Trial, whose line already gives the price.
    static let subscribeShort = "Subscribe"
    /// Subscribe alone (on a trial, or the trial used), so it says the price.
    static let subscribe = "Subscribe ($12 a year)"
    static let alreadySubscribed = "Already subscribed?"
    static let signInButton = "Sign in to Farnsworth"
    static let manage = "Manage Subscription\u{2026}"
    static let sendLink = "Send Link"
    static let emailSentLine = "Check your email. Open the link on this Mac, or type the code:"
    static let signInSubmit = "Sign In"
    /// A newer request voids an older code, so say which email to read.
    static let newestEmailLine = "Use the newest email if you asked more than once."
    static let remove = "Remove"
    static let cancel = "Cancel"
    static let chooseTitle = "Which subscription should this Mac use?"
    static let useThisOne = "Use This One"
    static let currentSubscriptionLine = "This Mac's current subscription"
    static let noMacsYet = "No Macs yet"
    static let freeLine = "Free"
    static let macsTitle = "Macs"
    static let perksTitle = "What a subscription adds"
    static let perkNotificationsTitle = "New mail notifications when Farnsworth is closed"
    static let perkNotificationsLine = "Delivered through our relay, even after you close the app."
    static let perkMacsTitle = "Up to 3 Macs"
    static let perkMacsLine = "Sign in on another Mac with your email."
    static let failureLine = "Could not reach Farnsworth. Try again in a moment."
    static let tooManyMacsLine = "This subscription is on 3 Macs already. Remove one to use it here."
    static let thisMac = "This Mac"
    /// A tester's or the founder's comp subscription: no end date to show and nothing to manage.
    static let compLine = "Free, with no end date."
    /// The relay's comp `through` (2100-01-01, relay/src/entitlement.ts COMP_THROUGH).
    static let compThrough = Date(timeIntervalSince1970: 4_102_444_800)

    /// An option's first line: "Subscribed through January 15, 2027", or "Free" for a comp subscription.
    static func optionTitle(_ option: SubscriptionOption, calendar: Calendar = .current,
                            locale: Locale = .current) -> String {
        guard !option.comp else { return freeLine }
        return "Subscribed through \(longDate(option.through, calendar: calendar, locale: locale))"
    }

    /// The Macs on an option, by model name: "MacBook Air, Mac mini", or "No Macs yet".
    static func optionMacs(_ option: SubscriptionOption) -> String {
        option.macs.isEmpty ? noMacsYet : option.macs.joined(separator: ", ")
    }

    static func trialLine(daysLeft: Int) -> String {
        "\(daysLeft) \(daysLeft == 1 ? "day" : "days") left in your free trial."
    }

    /// How much of the trial is used, 0 to 1: days used of 14.
    static func trialProgress(daysLeft: Int) -> Double {
        min(1, max(0, Double(trialDays - daysLeft) / Double(trialDays)))
    }

    static func subscribedLine(through: Date, calendar: Calendar = .current, locale: Locale = .current) -> String {
        "Subscribed through \(longDate(through, calendar: calendar, locale: locale))."
    }

    /// "1 of 3", beside the Macs heading.
    static func macCount(_ count: Int) -> String { "\(count) of \(macLimit)" }

    /// A Mac row's second line: "Last seen just now" within a minute, else "Last seen 3 days ago".
    static func lastSeenLine(_ mac: MacEntry, now: Date, locale: Locale = .current) -> String {
        guard abs(now.timeIntervalSince(mac.lastSeen)) >= 60 else { return "Last seen just now" }
        let formatter = RelativeDateTimeFormatter()
        formatter.dateTimeStyle = .numeric
        formatter.unitsStyle = .full
        formatter.locale = locale
        return "Last seen \(formatter.localizedString(for: mac.lastSeen, relativeTo: now))"
    }

    /// The SF Symbol for a Mac, from the model name the relay lists ("Mac mini (2024)", "MacBook Air", or a
    /// bare identifier such as "Macmini9,1" when the Mac had no product name). `macstudio` is used only where
    /// this macOS has it; anything unknown is a desktop.
    static func macSymbol(for model: String, available: (String) -> Bool = symbolExists) -> String {
        let name = model.lowercased()
        if name.contains("macbook") { return "laptopcomputer" }
        if name.contains("mac mini") || name.hasPrefix("macmini") { return "macmini" }
        if name.contains("imac") { return "desktopcomputer" }
        if name.contains("mac studio"), available("macstudio") { return "macstudio" }
        return "desktopcomputer"
    }

    nonisolated static func symbolExists(_ name: String) -> Bool {
        NSImage(systemSymbolName: name, accessibilityDescription: nil) != nil
    }

    private static func longDate(_ date: Date, calendar: Calendar, locale: Locale) -> String {
        var style = Date.FormatStyle(date: .long, time: .omitted, locale: locale, calendar: calendar,
                                     timeZone: calendar.timeZone)
        style.locale = locale
        return date.formatted(style)
    }

    // MARK: What each state shows

    enum Button: Equatable { case startTrial, subscribe, manage }

    /// The pill beside "Farnsworth" in the header card.
    enum Pill: Equatable {
        case subscribed, free, trial

        var title: String {
            switch self {
            case .subscribed: "Subscribed"
            case .free: "Free"
            case .trial: "Trial"
            }
        }
    }

    struct Layout: Equatable {
        var pill: Pill?
        /// The header card's one line under "Farnsworth".
        var description: String
        /// Days used of the trial, 0 to 1, for the bar under the trial's line; nil outside a trial.
        var trialProgress: Double?
        var buttons: [Button]
        /// The button drawn in the accent; nil when none is.
        var primary: Button?
        var subscribeTitle: String
        /// "Already subscribed? Sign in to Farnsworth", and the sign-in steps under it.
        var offersSignIn: Bool
        /// The Macs on the subscription; otherwise what a subscription adds.
        var listsMacs: Bool
        /// The header card's name line; the free-while-reviewing states name why instead.
        var title = "Farnsworth"
    }

    /// `paidThrough` is the relay's paid-through date for a paid subscription; without it (an older relay) the
    /// subscribed line falls back to the entitlement's `through`.
    /// `offer` has no default (final review, 2026-12-11): a caller that forgets it must not sell.
    static func layout(for state: SubscriptionState, paidThrough: Date? = nil, offer: SubscriptionOffer,
                       calendar: Calendar = .current, locale: Locale = .current) -> Layout {
        switch state {
        case .none where offer == .unknown, .trial where offer == .unknown:
            // The relay has never answered (founder, 2026-12-12): neither the closed beta nor the trial is known
            // to be true. Signing in needs the server too. The pane asks again while it shows.
            Layout(pill: nil, description: unreachedLine, trialProgress: nil, buttons: [], primary: nil,
                   subscribeTitle: subscribe, offersSignIn: false, listsMacs: false)
        case .none where offer != .onSale, .trial where offer != .onSale:
            // Nothing is sold while the relay does not offer it, a trial started before the switch included:
            // nothing happens when that trial ends while notifications are not held back, so it gets no
            // countdown either. Signing in stays: a subscription made on another Mac still opens here.
            Layout(pill: nil, description: freeInBetaLine, trialProgress: nil, buttons: [], primary: nil,
                   subscribeTitle: subscribe, offersSignIn: true, listsMacs: false, title: freeInBetaTitle)
        case .none(let trialUsed) where trialUsed:
            Layout(pill: nil, description: trialEndedLine, trialProgress: nil, buttons: [.subscribe],
                   primary: .subscribe, subscribeTitle: subscribe, offersSignIn: true, listsMacs: false)
        case .none:
            Layout(pill: nil, description: noneLine, trialProgress: nil, buttons: [.startTrial, .subscribe],
                   primary: .startTrial, subscribeTitle: subscribeShort, offersSignIn: true, listsMacs: false)
        case .trial(let daysLeft, _):
            Layout(pill: .trial, description: trialLine(daysLeft: daysLeft),
                   trialProgress: trialProgress(daysLeft: daysLeft), buttons: [.subscribe], primary: .subscribe,
                   subscribeTitle: subscribe, offersSignIn: true, listsMacs: false)
        case .subscribed(let through) where through >= compThrough:
            Layout(pill: .free, description: compLine, trialProgress: nil, buttons: [], primary: nil,
                   subscribeTitle: subscribe, offersSignIn: false, listsMacs: true)
        case .subscribed(let through):
            Layout(pill: .subscribed,
                   description: subscribedLine(through: paidThrough ?? through, calendar: calendar, locale: locale),
                   trialProgress: nil, buttons: [.manage], primary: nil, subscribeTitle: subscribe,
                   offersSignIn: false, listsMacs: true)
        }
    }

    /// The sign-in steps show when the person asked for them where sign-in is offered, and whenever a sign-in is
    /// under way or ended in a message, whatever the state: a link can arrive with Settings closed, on any tab.
    static func showsSignInSection(layout: Layout, step: SubscriptionModel.SignInStep, asked: Bool) -> Bool {
        step != .idle || (layout.offersSignIn && asked)
    }

    /// The line under the header card's buttons: the subscribe notice, else the could-not-reach line after a
    /// failure.
    static func lineUnderButtons(notice: String?, failed: Bool) -> String? {
        notice ?? (failed ? failureLine : nil)
    }

    static func title(_ button: Button, in layout: Layout) -> String {
        switch button {
        case .startTrial: startTrial
        case .subscribe: layout.subscribeTitle
        case .manage: manage
        }
    }

    // MARK: View

    let model: any SubscriptionPaneModel
    let now: Date
    @Environment(\.palette) private var palette
    @Environment(\.colorScheme) private var scheme
    @State private var showingSignIn: Bool
    @State private var email = ""
    @State private var code = ""
    @State private var working = false
    @State private var couldNotOpen = false

    init(model: any SubscriptionPaneModel, showingSignIn: Bool = false, now: Date = Date()) {
        self.model = model
        self.now = now
        _showingSignIn = State(initialValue: showingSignIn)
    }

    var body: some View {
        let layout = Self.layout(for: model.state, paidThrough: model.paidThrough, offer: model.offer)
        let showsSignIn = Self.showsSignInSection(layout: layout, step: model.signInStep, asked: showingSignIn)
        Form {
            Section {
                header(layout)
                if let line = Self.lineUnderButtons(notice: model.subscribeNotice,
                                                    failed: model.lastActionFailed || couldNotOpen) {
                    Text(line).foregroundStyle(.secondary)
                }
            }
            if showsSignIn { signInSection }
            if layout.listsMacs {
                macsSection
            } else if !showsSignIn {
                perksSection
            }
            if layout.offersSignIn && !showsSignIn {
                // A row of its own: a grouped form on macOS draws every row on its section's card (a clear
                // row background is ignored), and a footer is what rule 1 forbids.
                Section { signInLine }
            }
        }
        .formStyle(.grouped)
        .task { await model.refreshUntilAnswered() }
    }

    // MARK: The header card

    private func header(_ layout: Layout) -> some View {
        HStack(alignment: .center, spacing: 14) {
            Image(nsImage: NSImage(named: NSImage.applicationIconName) ?? NSImage())
                .resizable()
                .interpolation(.high)
                .frame(width: Self.iconSize, height: Self.iconSize)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text(layout.title).fontWeight(.semibold)
                    if let pill = layout.pill { StatusPill(pill: pill) }
                }
                Text(layout.description).foregroundStyle(.secondary)
                if let progress = layout.trialProgress {
                    ProgressView(value: progress)
                        .progressViewStyle(.linear)
                        .tint(palette.accent.color)
                        .frame(width: 220)
                        .padding(.top, 5)
                        .accessibilityLabel(layout.description)
                }
            }
            Spacer(minLength: 12)
            // Stacked, right-aligned, as mocked: two buttons side by side squeezed the line beside them.
            VStack(alignment: .trailing, spacing: 6) {
                ForEach(layout.buttons, id: \.self) { button in
                    headerButton(button, in: layout)
                }
            }
        }
        .padding(.vertical, 6)
    }

    @ViewBuilder
    private func headerButton(_ button: Button, in layout: Layout) -> some View {
        let control = SwiftUI.Button(Self.title(button, in: layout)) { act(button) }.disabled(working)
        if layout.primary == button {
            control.buttonStyle(.borderedProminent).tint(Self.primaryFill(dark: scheme == .dark).color)
        } else {
            control
        }
    }

    /// The primary button's fill, under white text. Light is the accent (#3B3BD9). Dark is NOT the dark accent:
    /// white on #8285F2 is about 3:1, so dark uses the mockup's darker indigo #5B5DE6 (about 5:1). Both are held
    /// to 4.5:1 against white by `SubscriptionSettingsTests`.
    static func primaryFill(dark: Bool) -> DSColor {
        dark ? .hex("#5B5DE6") : Palette.light.accent
    }

    private func act(_ button: Button) {
        working = true
        couldNotOpen = false
        Task {
            switch button {
            case .startTrial:
                await model.startTrial()
            case .subscribe:
                let url = await model.subscribeURL()
                // Refused because the relay stopped offering it: the refresh that followed redraws this pane as
                // free during the closed beta, so nothing failed and no failure line shows.
                if url == nil && model.offer != .onSale { break }
                open(url)
            case .manage:
                await open(await model.manageURL())
            }
            working = false
        }
    }

    private func open(_ url: URL?) {
        guard let url else { return couldNotOpen = true }
        NSWorkspace.shared.open(url)
    }

    // MARK: Under the card

    private var perksSection: some View {
        Section {
            perkRow(symbol: "bell.badge", title: Self.perkNotificationsTitle, line: Self.perkNotificationsLine)
            perkRow(symbol: "laptopcomputer", title: Self.perkMacsTitle, line: Self.perkMacsLine)
        } header: {
            Text(Self.perksTitle)
        }
    }

    private func perkRow(symbol: String, title: String, line: String) -> some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: symbol)
                .foregroundStyle(palette.accent.color)
                .frame(width: 24, height: 24)
                .background(palette.accentTint.color, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .accessibilityHidden(true)
            LabeledContent {
                EmptyView()
            } label: {
                Text(title)
                Text(line)
            }
        }
    }

    /// "Already subscribed? Sign in to Farnsworth", under the sections where sign-in is offered.
    private var signInLine: some View {
        HStack(spacing: 4) {
            Text(Self.alreadySubscribed).foregroundStyle(.secondary)
            // The accent, not system blue, so the pane uses one brand color.
            SwiftUI.Button(Self.signInButton) { showingSignIn = true }
                .buttonStyle(.link)
                .foregroundStyle(palette.accent.color)
        }
    }

    private var macsSection: some View {
        Section {
            ForEach(model.macs, id: \.id) { mac in
                macRow(mac, removable: mac.id != model.thisMacHandle)
            }
        } header: {
            HStack {
                Text(Self.macsTitle)
                Spacer()
                Text(Self.macCount(model.macs.count)).fontWeight(.regular).foregroundStyle(.secondary)
            }
        }
    }

    private func macRow(_ mac: MacEntry, removable: Bool) -> some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: Self.macSymbol(for: mac.model))
                .font(.title2)
                .foregroundStyle(.secondary)
                .frame(width: 30)
                .accessibilityHidden(true)
            LabeledContent {
                if removable {
                    SwiftUI.Button(Self.remove) { Task { await model.removeMac(mac.id) } }
                } else if mac.id == model.thisMacHandle {
                    ThisMacTag()
                }
            } label: {
                Text(mac.model)
                Text(Self.lastSeenLine(mac, now: now))
            }
        }
    }

    // MARK: Signing in

    @ViewBuilder
    private var signInSection: some View {
        Section {
            switch model.signInStep {
            case .idle, .failed:
                LabeledContent {
                    HStack {
                        TextField("Email", text: $email, prompt: Text("you@example.com"))
                            .labelsHidden()
                            .textContentType(.emailAddress)
                            .frame(width: 200)
                        SwiftUI.Button(Self.sendLink) { Task { await model.requestSignIn(email: email) } }
                            .disabled(email.trimmingCharacters(in: .whitespaces).isEmpty)
                        cancelButton
                    }
                } label: {
                    Text("Email")
                }
            case .emailSent:
                LabeledContent {
                    HStack {
                        TextField("Code", text: $code, prompt: Text("12345678"))
                            .labelsHidden()
                            .frame(width: 120)
                        SwiftUI.Button(Self.signInSubmit) { Task { await model.enterCode(code) } }
                            .disabled(code.trimmingCharacters(in: .whitespaces).isEmpty)
                        cancelButton
                    }
                } label: {
                    Text(Self.emailSentLine)
                    Text(Self.newestEmailLine)
                }
            case .tooManyMacs(let list):
                LabeledContent {
                    cancelButton
                } label: {
                    Text(Self.tooManyMacsLine)
                }
                ForEach(list, id: \.id) { mac in macRow(mac, removable: true) }
            case .chooseSubscription(let options):
                LabeledContent {
                    cancelButton
                } label: {
                    Text(Self.chooseTitle)
                }
                ForEach(options, id: \.id) { option in optionRow(option) }
            }
            if case .failed(let message) = model.signInStep {
                Text(message).foregroundStyle(.secondary)
            }
        }
    }

    /// Each step's Cancel sits on that step's own row, so cancelling costs the pane no height.
    private var cancelButton: some View {
        SwiftUI.Button(Self.cancel) { cancelSignIn() }
    }

    /// Back to where the pane started: the sign-in section closes and nothing is pending.
    private func cancelSignIn() {
        model.cancelSignIn()
        showingSignIn = false
        email = ""
        code = ""
    }

    private func optionRow(_ option: SubscriptionOption) -> some View {
        LabeledContent {
            SwiftUI.Button(Self.useThisOne) {
                working = true
                Task {
                    await model.chooseSubscription(option.id)
                    working = false
                }
            }
            .disabled(working)
        } label: {
            Text(Self.optionTitle(option))
            Text(Self.optionMacs(option))
            if option.current { Text(Self.currentSubscriptionLine) }
        }
    }
}

/// The status pill beside "Farnsworth": the palette's accent for Subscribed and Free, amber for a trial (the
/// mockup's colors), each on a faint tint of itself.
private struct StatusPill: View {
    let pill: SubscriptionSettingsPane.Pill
    @Environment(\.palette) private var palette
    @Environment(\.colorScheme) private var scheme

    /// Amber, light and dark (mockup 2026-12-09): text #9A6200 on 12% #C88200; text #F2C14E on 16% #FFB400.
    static func amber(dark: Bool) -> (text: DSColor, fill: DSColor) {
        dark ? (.hex("#F2C14E"), .rgba(255, 180, 0, 0.16)) : (.hex("#9A6200"), .rgba(200, 130, 0, 0.12))
    }

    var body: some View {
        let colors: (text: DSColor, fill: DSColor) = pill == .trial
            ? Self.amber(dark: scheme == .dark) : (text: palette.accent, fill: palette.accentTint)
        Text(pill.title)
            .font(.caption.weight(.semibold))
            .padding(.horizontal, 7)
            .padding(.vertical, 1)
            .foregroundStyle(colors.text.color)
            .background(colors.fill.color, in: Capsule())
    }
}

/// "This Mac" on its own row in the Macs list, where another Mac's row has Remove.
private struct ThisMacTag: View {
    var body: some View {
        Text(SubscriptionSettingsPane.thisMac)
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 7)
            .padding(.vertical, 1)
            .overlay(Capsule().strokeBorder(.secondary.opacity(0.5), lineWidth: 1))
    }
}
