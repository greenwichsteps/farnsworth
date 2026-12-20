import SwiftUI
import MailStore

/// The Settings window (GRE-448, the first slice of GRE-184). The app declares a `Settings` scene, so
/// macOS supplies the window and the app menu's "Settings…" (⌘,).
///
/// A `TabView`. Vacation landed second; the rest of GRE-184 (signatures and send-as, filters, label
/// colours, keymap, accounts) slots in as further tabs.
///
/// It is a separate window, not a sheet, so it needs no `MailboxCoordinator.isModalPresented` entry:
/// while it is key the mailbox window's `focusedSceneValue` should be absent and the Message menu
/// disables. That is inferred from how the focused scene value scopes to the key window, not measured,
/// so it is on the live-verify list.
/// **Two rules every tab follows (founder, 2026-12-01), so the window reads as one thing:**
/// 1. A setting's description sits under its own name, as the second `Text` of its label, in the
///    form's own secondary style: never a separate row, a section footer, or a custom font size.
/// 2. A tab that is about one account at a time lists the accounts on the left
///    (`SettingsAccountColumns`, or Accounts' own list) and shows the chosen account on the right.
public struct SettingsView: View {
    /// For the trusted senders list (GRE-188). Nil until the mailbox window has opened the store, and the
    /// list reads as empty until then.
    let store: MailStore?
    /// Gmail's vacation responder, nil until the account is signed in (GRE-207). Unlike the store it
    /// is not a local thing we can read early: there is nothing to show before there is an account.
    let vacation: (any VacationResponding)?
    /// Creating, renaming, recolouring and deleting labels (GRE-192, GRE-217).
    let labels: any LabelManaging
    /// Gmail's server-side filters (GRE-203).
    let filters: any FilterManaging
    /// A write in Settings > Filters, by account (GRE-577 review M5): the mailbox re-reads its blocks.
    let onFiltersChanged: (String) -> Void
    /// Adding and removing an account (GRE-205), consumed by the Accounts tab built below.
    let accountManagement: any AccountManaging
    /// Told about the account list after every add or remove (GRE-205 task 9's scope write and the
    /// sign-out wire). Opaque here on purpose: this view never names `SessionModel` or
    /// `MailboxCoordinator`, only reports the store's own account list to whoever the app target
    /// wired up to receive it.
    let onAccountsChanged: (([Account]) -> Void)?
    /// What the mailbox window's `MailboxCoordinator.syncFailures` currently holds (GRE-205, task 11),
    /// asked for fresh whenever the Accounts pane rebuilds its rows. Opaque for the same reason as the
    /// two closures above: this view never names `MailboxCoordinator`, only asks the app target for the
    /// current answer and hands it to `AccountsSettingsModel`.
    let currentSyncFailures: () -> [AccountSyncFailure]
    /// What the mailbox window's `MailboxCoordinator.backfillProgress` currently holds (progressive
    /// sync, 2026-09-25), read fresh for the same reason as `currentSyncFailures` above.
    let currentBackfill: () -> [String: BackfillProgress]
    let currentSynced: () -> Set<String>
    /// Told which account the Accounts pane has a setup sheet up for, or nil (GRE-384 final review
    /// M2), so the mailbox window never presents the same account's sheet at the same time. Opaque
    /// for the same reason as `onAccountsChanged`.
    let onAccountSetupChanged: ((String?) -> Void)?
    /// Told when an account was signed in again from the Accounts pane (founder, 2026-09-29), so the
    /// mailbox window drops its stale failure and syncs. Opaque for the same reason as the others.
    let onSignedInAgain: ((String) -> Void)?
    /// Told when an account granted the identity scopes (GRE-284), so push registrations refresh.
    let onIdentityConnected: ((String) -> Void)?
    /// Told when an account's Contacts switch changed (GRE-381), so the mailbox's photos follow.
    /// Opaque for the same reason as the others.
    let onContactsChanged: ((String, Bool) -> Void)?
    /// Reset Local Copy, run by the mailbox window's coordinator (founder, 2026-09-29). Returns nil
    /// when there is no mailbox to run it, which disables the button.
    let resetLocalCopy: (() -> ((String) async -> LocalCopyResetOutcome)?)?
    /// Settings > General > Other apps (GRE-655). Nil leaves the section out (previews).
    let scripting: ScriptingSettings?

    /// Held by the window rather than by the pane, so a trip to General and back does not throw away
    /// unsaved vacation edits (founder, 2026-09-23).
    @State private var vacationModel = VacationModel()
    /// The label set (GRE-192 / GRE-217). Nil until the mailbox window has opened the store, for the
    /// same reason `store` is: the pane shows nothing rather than an empty list it cannot explain.
    @State private var labelModel: LabelSettingsModel?
    /// Gmail's filters (GRE-203). Built with the label model, for the same reason.
    @State private var filterModel: FilterSettingsModel?
    /// Adding, removing and reordering accounts (GRE-205). Built with the label model, for the same
    /// reason: no store, nothing to list.
    @State private var accountsModel: AccountsSettingsModel?

    public init(store: MailStore? = nil, vacation: (any VacationResponding)? = nil,
                labels: any LabelManaging = NoLabelManaging(),
                filters: any FilterManaging = NoFilterManaging(),
                accountManagement: any AccountManaging = NoAccountManagement(),
                onAccountsChanged: (([Account]) -> Void)? = nil,
                currentSyncFailures: @escaping () -> [AccountSyncFailure] = { [] },
                currentBackfill: @escaping () -> [String: BackfillProgress] = { [:] },
                currentSynced: @escaping () -> Set<String> = { [] },
                onAccountSetupChanged: ((String?) -> Void)? = nil,
                onContactsChanged: ((String, Bool) -> Void)? = nil,
                onSignedInAgain: ((String) -> Void)? = nil,
                onIdentityConnected: ((String) -> Void)? = nil,
                resetLocalCopy: (() -> ((String) async -> LocalCopyResetOutcome)?)? = nil,
                onFiltersChanged: @escaping (String) -> Void = { _ in },
                scripting: ScriptingSettings? = nil) {
        self.scripting = scripting
        self.onFiltersChanged = onFiltersChanged
        self.store = store
        self.vacation = vacation
        self.labels = labels
        self.filters = filters
        self.accountManagement = accountManagement
        self.onAccountsChanged = onAccountsChanged
        self.currentSyncFailures = currentSyncFailures
        self.currentBackfill = currentBackfill
        self.currentSynced = currentSynced
        self.onAccountSetupChanged = onAccountSetupChanged
        self.onSignedInAgain = onSignedInAgain
        self.onIdentityConnected = onIdentityConnected
        self.onContactsChanged = onContactsChanged
        self.resetLocalCopy = resetLocalCopy
    }

    /// For the Signatures pane. Read from the environment like the compose window does, rather than
    /// taken as another initialiser argument on a call site the type-checker already struggles with.
    @Environment(\.sendAs) private var sendAs
    /// Settings is its own window, so it does not inherit the mailbox window's palette: without this
    /// every view here read the light default in dark mode (titles drew dark on dark, GRE-383).
    @Environment(\.colorScheme) private var scheme
    /// Subscription plan, Task 11: nil in a build without our Google client, which has no subscription.
    @Environment(SubscriptionModel.self) private var subscription: SubscriptionModel?

    @State private var navigation = SettingsNavigation.shared

    private var availableTabs: Set<SettingsTab> {
        var tabs: Set<SettingsTab> = [.general, .notifications, .viewing, .signatures]
        if let subscription, Self.showsSubscriptionTab(model: subscription, hasBuiltInClient: accountManagement.clientReader.hasBuiltInClient) {
            tabs.insert(.subscription)
        }
        if accountsModel != nil { tabs.insert(.accounts) }
        if labelModel != nil { tabs.insert(.labels) }
        if filterModel != nil { tabs.insert(.filters) }
        return tabs
    }

    private var tabSelection: Binding<SettingsTab> {
        Binding(get: { SettingsTab.effective(navigation.requested, available: availableTabs) },
                set: { navigation.requested = $0 })
    }

    /// The Subscription tab is there only with a model, and a model exists only in a build with our client;
    /// the flag is checked again here so a stray model cannot show a tab a public build must not have.
    static func showsSubscriptionTab(model: (any SubscriptionPaneModel)?, hasBuiltInClient: Bool) -> Bool {
        model != nil && hasBuiltInClient
    }

    /// Every tab is as wide as Accounts (founder, 2026-12-01): with eight tabs, a narrower window folds
    /// the last ones into a ">>" menu, from which Labels and Filters could not even be chosen. Each tab
    /// still carries its own frame, so the window takes the selected tab's height.
    static var width: CGFloat { AccountsSettingsPane.width }
    /// Each tab's own height (2026-11-10 product review). A tab with none kept the previous tab's, so
    /// Notifications and Signatures opened 808 pt tall after Accounts, and General (646 pt of content
    /// since its sections) was cut off at 450. macOS places the window for the first tab, so General's
    /// real height also keeps the taller tabs on screen. 750 since GRE-655's Other apps section (its form
    /// renders to about 717 pt); still shorter than Accounts' 800.
    static let generalHeight: CGFloat = 750
    static let viewingHeight: CGFloat = 320
    static let notificationsHeight: CGFloat = 200

    public var body: some View {
        // Founder, 2026-12-01, after another Mac mail app: General (this Mac, and Undo send delay), Accounts (where
        // setup starts; each account's own settings, notifications, Inbox Categories and Vacation),
        // Notifications (the whole app's), Viewing, Signatures, then how mail is organized (Labels,
        // Filters). Was 2026-11-10's General / Accounts / Notifications / Signatures / Vacation / Labels
        // / Filters. A Composing tab came and went the same day: it was left with one setting.
        // Subscription (2026-12-08, only in a build with our client) sits right of General (founder,
        // 2026-12-09; it was first). The order is `SettingsTab.allCases`'s.
        TabView(selection: tabSelection) {
            GeneralSettingsPane(scripting: scripting)
                .belowToolbar()
                .frame(width: Self.width, height: Self.generalHeight)
                .tabItem { Label("General", systemImage: "gearshape") }
                    .tag(SettingsTab.general)
            if let subscription, Self.showsSubscriptionTab(model: subscription, hasBuiltInClient: accountManagement.clientReader.hasBuiltInClient) {
                SubscriptionSettingsPane(model: subscription)
                    .belowToolbar()
                    .frame(width: Self.width, height: SubscriptionSettingsPane.height)
                    .tabItem { Label("Subscription", systemImage: "creditcard") }
                    .tag(SettingsTab.subscription)
            }
            if let accountsModel {
                AccountsSettingsPane(model: accountsModel, vacation: vacation, vacationModel: vacationModel,
                                     store: store)
                    .frame(width: AccountsSettingsPane.width, height: AccountsSettingsPane.height)
                    .tabItem { Label("Accounts", systemImage: "person.2") }
                    .tag(SettingsTab.accounts)
            }
            NotificationSettingsPane()
                .belowToolbar()
                .frame(width: Self.width, height: Self.notificationsHeight)
                .tabItem { Label("Notifications", systemImage: "bell") }
                    .tag(SettingsTab.notifications)
            ViewingSettingsPane(store: store)
                .belowToolbar()
                .frame(width: Self.width, height: Self.viewingHeight)
                .tabItem { Label("Viewing", systemImage: "eyeglasses") }
                    .tag(SettingsTab.viewing)
            // As tall as Accounts: its list is one row per address, and five read with a scroll at the
            // shared 560 (founder, 2026-12-01).
            SignatureSettingsPane(sendAs: sendAs, store: store)
                .frame(width: SettingsAccountColumns<EmptyView>.width, height: SignatureSettingsPane.height)
                .tabItem { Label("Signatures", systemImage: "signature") }
                    .tag(SettingsTab.signatures)
            if let labelModel {
                LabelSettingsPane(model: labelModel)
                    .frame(width: SettingsAccountColumns<EmptyView>.width, height: SettingsAccountColumns<EmptyView>.height)
                    .tabItem { Label("Labels", systemImage: "tag") }
                    .tag(SettingsTab.labels)
            }
            if let filterModel {
                FilterSettingsPane(model: filterModel)
                    .frame(width: SettingsAccountColumns<EmptyView>.width, height: SettingsAccountColumns<EmptyView>.height)
                    .tabItem { Label("Filters", systemImage: "line.3.horizontal.decrease.circle") }
                    .tag(SettingsTab.filters)
            }
        }
        .environment(\.palette, scheme == .dark ? .dark : .light)
        // Settings' text can be selected and copied (founder, 2026-11-04). Lists opt back out, so a
        // click on a row selects the row rather than starting a text selection.
        .textSelection(.enabled)
        // Built once the store exists, and rebuilt if it arrives late. `SettingsView` can be on
        // screen before the mailbox window has opened the store (GRE-188 left the same shape for the
        // trusted-sender list).
        .task(id: store == nil) {
            guard let store, labelModel == nil else { return }
            let accounts = AccountsSettingsModel(store: store, accounts: accountManagement,
                                                 currentFailures: currentSyncFailures,
                                                 currentBackfill: currentBackfill,
                                                 currentSynced: currentSynced)
            accounts.onAccountsChanged = onAccountsChanged
            accounts.onAccountSetupChanged = onAccountSetupChanged
            accounts.onSignedInAgain = onSignedInAgain
            accounts.onIdentityConnected = onIdentityConnected
            accounts.onContactsChanged = onContactsChanged
            // Asked for at the moment of the click rather than captured here: the mailbox's
            // coordinator may not exist yet when Settings opens, or may have been rebuilt since.
            if let resetLocalCopy {
                accounts.resetLocalCopy = { id in
                    guard let run = resetLocalCopy() else {
                        return .failed("Farnsworth isn't ready yet. Try again once your mail is showing.")
                    }
                    return await run(id)
                }
            }
            accountsModel = accounts
            // GRE-511 Task 4: the first account, in `store.accounts()` order (sortIndex, then
            // addedAt), stands in for the picker's own selection at construction -- the picker itself
            // then owns which account each pane shows. With no accounts at all there is nothing for
            // Labels or Filters to manage, so they are left unbuilt (their tabs simply do not appear,
            // above) rather than given a made-up account id to write to.
            guard let accountId = (try? await store.accounts())?.first?.id else { return }
            labelModel = LabelSettingsModel(store: store, labels: labels, accountId: accountId)
            filterModel = FilterSettingsModel(store: store, filtering: filters, accountId: accountId,
                                              onFiltersChanged: onFiltersChanged)
        }
        // On the WINDOW, not on the Vacation pane: the edits survive a trip to General, so the window
        // can be closed from a tab showing none of them (founder, 2026-09-23).
        .background(closeGuard)
    }

    /// Nothing to guard until there is an account to save to.
    @ViewBuilder
    private var closeGuard: some View {
        if let vacation {
            WindowCloseGuard(isDirty: vacationModel.hasUnsavedChanges,
                             canSave: vacationModel.canSave,
                             blocker: vacationModel.blocker,
                             save: {
                                 await vacationModel.save(to: vacation)
                                 // `saveError` alone would miss a save that never ran; the dirty flag
                                 // is the same fact the guard asked about in the first place.
                                 guard vacationModel.hasUnsavedChanges else { return nil }
                                 return vacationModel.saveError ?? "The responder was not saved."
                             })
        }
    }
}

extension View {
    /// A one-column tab starts below a separator, as the two-column tabs do (`SettingsAccountColumns`):
    /// a form's scroll view reaching up under the toolbar gets its own scroll pocket there, which tints
    /// the toolbar strip as the form scrolls (founder, 2026-12-01; the two-column fix was 2026-11-29).
    func belowToolbar() -> some View {
        VStack(spacing: 0) {
            Divider()
            self
        }
    }
}

/// General: how Farnsworth looks, sends, and fits into this Mac (founder, 2026-12-01). Reading moved to
/// its own tab, Viewing.
///
/// Every control binds to the stored value the rest of the app reads, never to a copy: View >
/// Appearance reads the same `appearance` value, so the menu and this picker cannot disagree.
struct GeneralSettingsPane: View {
    @AppStorage(AppearanceSetting.storageKey) private var appearance = AppearanceSetting.system
    @AppStorage(UndoSendDelay.storageKey) private var undoSendDelay = UndoSendDelay.defaultSeconds
    @State private var mac: MacContactsSetting
    let scripting: ScriptingSettings?

    init(mac: MacContactsSetting = MacContactsSetting(), scripting: ScriptingSettings? = nil) {
        _mac = State(initialValue: mac)
        self.scripting = scripting
    }
    @AppStorage(KeyboardPreset.storageKey) private var keyboardPreset = KeyboardPreset.defaultValue
    @AppStorage(SpotlightSetting.storageKey) private var showInSpotlight = SpotlightSetting.defaultValue

    var body: some View {
        Form {
            Section {
                Picker("Appearance", selection: $appearance) {
                    ForEach(AppearanceSetting.allCases) { option in
                        Text(option.title).tag(option)
                    }
                }
                // Applied on change as well as stored, exactly as `AppearanceCommands` does.
                .onChange(of: appearance) { _, option in option.apply() }
                // GRE-404. `RootView` pushes the same stored value into the coordinator.
                Picker(selection: $keyboardPreset) {
                    ForEach(KeyboardPreset.allCases) { Text($0.title).tag($0) }
                } label: {
                    Text("Keyboard shortcuts")
                    Text(KeyboardPreset.caption)
                }
                // GRE-200, here since 2026-12-01 (founder: no Composing tab for one setting). The message
                // really is held this long: it sits in Gmail as a draft until the window expires.
                Picker("Undo send delay", selection: $undoSendDelay) {
                    ForEach(UndoSendDelay.options, id: \.self) { seconds in
                        Text(UndoSendDelay.title(seconds)).tag(seconds)
                    }
                }
            }
            Section("This Mac") {
                // Whether email links (`mailto:`) open a Farnsworth message (founder, 2026-09-29).
                DefaultMailAppRow()
                // One switch for every account (GRE-383): names, photos and suggestions from this Mac's
                // Contacts app (founder, 2026-12-01: it is about this Mac, not about composing).
                Toggle(isOn: Binding(get: { mac.isOn }, set: { on in Task { await mac.setOn(on) } })) {
                    Text(ServiceCopy.macContactsTitle)
                    Text(ServiceCopy.macContactsDetail)
                    if let note = mac.note { Text(note) }
                }
                // GRE-578. One switch for every account; `SpotlightIndexer` reads it fresh every round,
                // so turning it off empties Spotlight within seconds.
                Toggle(isOn: $showInSpotlight) {
                    Text(SpotlightSetting.title)
                    Text(SpotlightSetting.caption)
                }
                // GRE-635. An app cannot add its own Focus filter; the person does, so say how and
                // open the pane.
                LabeledContent {
                    Button(FocusSettingsLink.button) { NSWorkspace.shared.open(FocusSettingsLink.url) }
                        .help("Opens Focus in System Settings")
                } label: {
                    Text(FocusSettingsLink.label)
                    Text(FocusSettingsLink.line)
                }
            }
            // GRE-655: scripting's two switches, the command line tool, and the guide for agents.
            if let scripting { OtherAppsSection(settings: scripting) }
        }
        .formStyle(.grouped)
    }
}

/// Viewing: how the list and an open conversation read (founder, 2026-12-01, after another Mac mail app).
struct ViewingSettingsPane: View {
    let store: MailStore?
    @AppStorage(ListMode.storageKey) private var organizeByConversation = ListMode.organizeByConversationDefault
    @AppStorage(ConversationOrder.storageKey) private var conversationOrder = ConversationOrder.defaultValue
    @AppStorage(MarkReadSetting.storageKey) private var markRead = MarkReadSetting.defaultValue
    @AppStorage(NextSelection.storageKey) private var nextSelection = NextSelection.defaultValue
    @AppStorage(RemoteImageSetting.storageKey) private var loadRemoteImages = RemoteImageSetting.defaultValue
    @State private var showingTrustedSenders = false

    var body: some View {
        Form {
            Section {
                // `RootView` pushes the same stored value into the coordinator.
                Toggle("Organize by conversation", isOn: $organizeByConversation)
                // Off with conversations off: a message shown on its own has no order to choose.
                Picker("Conversation order", selection: $conversationOrder) {
                    ForEach(ConversationOrder.allCases) { Text($0.title).tag($0) }
                }
                .disabled(!organizeByConversation)
                // Founder, 2026-09-29. `RootView` pushes the same stored value into the coordinator.
                Picker("Mark as read", selection: $markRead) {
                    ForEach(MarkReadSetting.allCases) { Text($0.title).tag($0) }
                }
                Picker("After archive or delete", selection: $nextSelection) {
                    ForEach(NextSelection.allCases) { Text($0.title).tag($0) }
                }
            }
            Section {
                // GRE-188 §7.4. `RootView` pushes this same stored value into the reading pane.
                Picker("Load remote images", selection: $loadRemoteImages) {
                    ForEach(RemoteImageSetting.allCases) { option in
                        Text(option.title).tag(option)
                    }
                }
                // The senders whose images always load, behind a button on the row they belong to.
                LabeledContent {
                    Button("Trusted Senders…") { showingTrustedSenders = true }
                } label: {
                    Text("Trusted senders")
                    Text("Senders whose remote images always load.")
                }
            }
        }
        .formStyle(.grouped)
        .sheet(isPresented: $showingTrustedSenders) {
            TrustedSendersSheet(store: store) { showingTrustedSenders = false }
        }
    }
}

/// Settings > Viewing > Trusted Senders… (GRE-188 §7.4): the exact addresses whose remote images
/// always load, each with a remove button. A sheet, opened from the "Load remote images" row.
struct TrustedSendersSheet: View {
    let store: MailStore?
    let done: () -> Void
    @State private var model = TrustedSendersModel()

    var body: some View {
        VStack(alignment: .leading, spacing: Space.s3) {
            Text("Trusted Senders").font(.headline)
            Text("Remote images in mail from these addresses always load.")
                .font(.caption)
                .foregroundStyle(.secondary)
            List {
                if model.senders.isEmpty {
                    Text("No trusted senders")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(model.senders, id: \.self) { address in
                        HStack {
                            Text(address)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer()
                            Button {
                                Task { await model.remove(address, from: store) }
                            } label: {
                                Image(systemName: "minus.circle")
                            }
                            .buttonStyle(.borderless)
                            .help("Remove")
                            .accessibilityLabel("Remove \(address)")
                        }
                    }
                }
            }
            .listStyle(.bordered)
            .textSelection(.disabled)
            .frame(minHeight: 180)
            HStack {
                Spacer()
                Button("Done", action: done)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(Space.s5)
        .frame(width: 400)
        // Keyed on the store's identity, so the list loads again once the store exists.
        .task(id: store.map { ObjectIdentifier($0) }) { await model.load(from: store) }
    }
}
