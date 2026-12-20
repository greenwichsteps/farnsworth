import SwiftUI
import MailStore

/// Settings > Accounts (GRE-205). Add a second mailbox, drag to reorder the sidebar's scope picker,
/// remove one and confirm first.
///
/// Apple Mail's layout (founder, 2026-11-04): the account list on the left, and everything for the
/// selected account on the right in a grouped form, edited in place. There is no Edit Account sheet:
/// a button that hid these settings did not look like what it did.
///
/// **This pane writes immediately and holds no unsaved state**, so unlike `VacationSettingsPane` it
/// does NOT join `WindowCloseGuard`: there is nothing a window close could discard, because nothing
/// here is a draft waiting on a Save button.
///
/// **The remove confirmation does NOT join `MailboxCoordinator.isModalPresented` either, and that is
/// verified rather than assumed.** That list exists because a document-modal SHEET does not change
/// which window is key, so the mailbox window's `.focusedSceneValue(\.mailbox, coordinator)` (set in
/// `RootView`) stays current and every `MailboxMenuCommands` accelerator reads a live coordinator
/// while the sheet sits on top of it -- that is exactly how ⌘⌫ trashed a thread behind the compose
/// sheet before GRE-440's guard. Settings is not a sheet: it is its own `Scene` (`FarnsworthApp`'s
/// `Settings { … }`), and nothing in that scene calls `.focusedSceneValue(\.mailbox,)`. The same
/// mechanism already covers the compose window once GRE-440 made it a real window rather than a
/// sheet -- `MailboxCoordinator.isModalPresented`'s own comment records that becoming a separate key
/// window is what makes `@FocusedValue(\.mailbox)` read nil and every accelerator disable itself, and
/// every `MailboxMenuCommands` action is written as `mailbox?.…`, so even a stale `.disabled` reading
/// cannot reach a real coordinator: the optional chain is simply nil while Settings is key. This was
/// not click-tested against the running app (no interactive access from here, same limit
/// `SettingsView`'s own header comment already names), so it stays reasoned-from-code rather than
/// measured; if it is ever wrong the failure mode is an accelerator DISABLED that should not be, not
/// a live keystroke reaching mail behind this window.
struct AccountsSettingsPane: View {
    let model: AccountsSettingsModel
    /// Gmail's vacation responder, for the Vacation sub-tab (founder, 2026-12-01). Nil until signed in.
    let vacation: (any VacationResponding)?
    /// Held by `SettingsView`, so unsaved responder edits survive a trip to another tab.
    let vacationModel: VacationModel?
    let store: MailStore?
    /// Only for the Add Account sheet's paid card and refusal, which follow it as the welcome screen's do. Nil in a
    /// build with no client of ours, which has no subscription.
    @Environment(SubscriptionModel.self) private var subscription: SubscriptionModel?
    /// Wider than the other tabs, as Apple Mail's Accounts pane is: a list beside a form.
    static let width: CGFloat = 680
    /// Tall enough for the whole form of an account with a note under a service, so nothing sits
    /// below the fold (measured headlessly, `RowOverflowTests`). 800 since the "Signs in through"
    /// row (`app/own-client-design.md`, 2026-12-08); it was 780.
    static let height: CGFloat = 800
    static let listWidth: CGFloat = 230

    @State private var selection: String?
    @State private var mac = MacContactsSetting()
    @State private var removing: AccountsSettingsModel.Removal?
    @State private var resetting: AccountsSettingsModel.Row?
    /// Which of the selected account's sub-tabs shows (another Mac mail app's three).
    @State private var section: AccountSection
    /// The account the list was moved to while the responder held unsaved edits: the prompt is up,
    /// and the move happens only once it is answered.
    @State private var pendingAccount: String?

    /// `selection` and `section` are for a headless render, which cannot wait for them to settle.
    init(model: AccountsSettingsModel, vacation: (any VacationResponding)? = nil,
         vacationModel: VacationModel? = nil, store: MailStore? = nil,
         selection: String? = nil, section: AccountSection = .account) {
        self.model = model
        self.vacation = vacation
        self.vacationModel = vacationModel
        self.store = store
        _selection = State(initialValue: selection)
        _section = State(initialValue: section)
    }

    var body: some View {
        // Below a separator, as Apple Mail's Settings: two scroll views reaching up under the toolbar
        // each get their own scroll pocket there, and the one under the pointer brightens, so the strip
        // changed color one column at a time (SettingsToolbarPocketTests).
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 0) {
                accountList
                    .frame(width: Self.listWidth)
                Divider()
                detail
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        // A pane with accounts always has one selected, so its settings show on opening. A selection
        // of a row that still exists is left alone.
        .onChange(of: model.rows.map(\.id), initial: true) { _, ids in
            if selection == nil || !ids.contains(selection!) { selection = ids.first }
        }
        .onChange(of: selection, initial: true) { _, id in
            Task { await model.select(id: id) }
        }
        .task {
            await model.load()
            // Settings cannot observe the mailbox's coordinator (separate Scene), so the pane polls
            // its row states, and its titles, which the mailbox's Account Added sheet can change
            // (GRE-384 M2). Order-preserving; see `refreshRows`. Cancelled with the pane.
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                await model.refreshRows()
            }
        }
        // Destructive and permanent from the app's side (the mail itself is untouched -- see
        // `confirmationMessage`), so this confirms before running, same shape as `LabelSettingsPane`'s
        // delete dialog.
        .confirmationDialog("Remove this account?", isPresented: .init(
            get: { removing != nil }, set: { if !$0 { removing = nil } }
        ), presenting: removing) { removal in
            Button("Remove \(removal.address)", role: .destructive) {
                Task {
                    await model.remove(id: removal.id)
                    removing = nil
                    if selection == removal.id { selection = nil }
                }
            }
            Button("Cancel", role: .cancel) { removing = nil }
        } message: { removal in
            Text(removal.message)
        }
        .confirmationDialog("Reset this account's local copy?", isPresented: .init(
            get: { resetting != nil }, set: { if !$0 { resetting = nil } }
        ), presenting: resetting) { row in
            Button("Reset \(row.address)", role: .destructive) {
                resetting = nil
                Task { await model.resetLocalCopy(id: row.id) }
            }
            Button("Cancel", role: .cancel) { resetting = nil }
        } message: { row in
            Text(model.resetConfirmationMessage(for: row.id))
        }
        // Moving to another account throws the responder's unsaved edits away, so this asks the question
        // the window close asks (`UnsavedChangesPrompt`), with the same buttons in the same order.
        .alert(UnsavedChangesPrompt.title, isPresented: Binding(
            get: { pendingAccount != nil },
            set: { if !$0 { pendingAccount = nil } }
        )) {
            if vacationModel?.canSave ?? false {
                Button("Save") { switchAfterPrompt(saving: true) }
                    .keyboardShortcut(.defaultAction)
            }
            Button("Cancel", role: .cancel) { pendingAccount = nil }
            Button("Don't Save", role: .destructive) { switchAfterPrompt(saving: false) }
        } message: {
            Text(UnsavedChangesPrompt.message(blocker: vacationModel?.blocker))
        }
        // The Add Account sheet, in the welcome screen's steps, then Account Added in the same sheet (GRE-383,
        // GRE-384; founder, 2026-12-11, "Two steps, like welcome"). One sheet for all of it, so the wait hands over
        // to Account Added without one sheet closing as another opens. Account Added has no Cancel; its defaults
        // are the decline.
        // Settings is its own window, so neither needs an `isModalPresented` entry (see this file's header).
        .sheet(isPresented: Binding(get: { model.addStep != nil || model.setup != nil }, set: { _ in })) {
            AddAccountSheet(model: model, mac: mac, offer: subscription?.offer ?? .unknown,
                            state: subscription?.state ?? .none(trialUsed: false),
                            keepAsking: { await subscription?.refreshUntilAnswered() })
        }
    }

    /// The list's selection, held back while the responder has unsaved edits until the prompt is
    /// answered, and not moved at all mid-save (the write must land on the account it started on).
    private var listSelection: Binding<String?> {
        Binding(get: { selection },
                set: { newValue in
                    switch Self.move(from: selection, to: newValue, vacation: vacationModel) {
                    case .move: selection = newValue
                    case .ask: pendingAccount = newValue
                    case .stay: break
                    }
                })
    }

    /// What a click on another account in the list does.
    enum Move: Equatable { case move, ask, stay }

    /// Ask first when the responder holds unsaved edits for the account being left; never move
    /// mid-save, since the write must land on the account it started on.
    static func move(from current: String?, to next: String?, vacation: VacationModel?) -> Move {
        guard next != current else { return .stay }
        guard let vacation else { return .move }
        guard vacation.canSwitchAccounts else { return .stay }
        return vacation.hasUnsavedChanges && vacation.accountId == current ? .ask : .move
    }

    /// A save that fails keeps the user on the account whose edits did not land, with the error in the
    /// responder's footer, rather than moving on and losing them.
    private func switchAfterPrompt(saving: Bool) {
        guard let target = pendingAccount else { return }
        pendingAccount = nil
        Task {
            if saving, let vacation, let vacationModel {
                await vacationModel.save(to: vacation)
                guard !vacationModel.hasUnsavedChanges else { return }
            }
            selection = target
        }
    }

    /// The accounts, with + and - beneath them, as Apple Mail's are.
    private var accountList: some View {
        VStack(spacing: 0) {
            List(selection: listSelection) {
                ForEach(model.rows) { row in
                    AccountRow(row: row, signingIn: model.signingInAgain == row.id,
                               signInAgain: { Task { await model.signInAgain(id: row.id) } },
                               cancel: { model.cancelSignInAgain() })
                        .tag(row.id)
                }
                .onMove { from, to in Task { await model.move(fromOffsets: from, toOffset: to) } }
            }
            .textSelection(.disabled)

            Divider()
            HStack(spacing: Space.s1) {
                Button {
                    model.beginAdd()
                } label: {
                    if model.isAdding {
                        ProgressView().controlSize(.small).frame(width: 14, height: 14)
                    } else {
                        Image(systemName: "plus")
                    }
                }
                .disabled(model.isAdding)
                .accessibilityLabel("Add Account")
                .help("Add Account")

                Button {
                    guard let selection else { return }
                    Task { removing = await model.prepareRemoval(id: selection) }
                } label: {
                    if model.isPreparingRemoval {
                        ProgressView().controlSize(.small).frame(width: 14, height: 14)
                    } else {
                        Image(systemName: "minus")
                    }
                }
                .disabled(selection == nil || model.isPreparingRemoval)
                .accessibilityLabel("Remove Account")
                .help("Remove Account")

                Spacer()
            }
            .buttonStyle(.borderless)
            .padding(.horizontal, Space.s3)
            .padding(.vertical, Space.s2)
        }
    }

    @ViewBuilder
    private var detail: some View {
        if let row = model.rows.first(where: { $0.id == selection }),
           let edited = model.detail, edited.accountID == row.id {
            VStack(spacing: 0) {
                Picker("", selection: $section) {
                    ForEach(AccountSection.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                .padding(.top, Space.s3)
                switch section {
                case .account, .categories:
                    AccountDetailForm(model: model, row: row, edited: edited, part: section,
                                      reset: { resetting = row })
                        // One form per account, so the Description's focus and commit belong to it.
                        .id(row.id)
                case .vacation:
                    if let vacationModel {
                        VacationEditor(vacation: vacation, model: vacationModel, store: store, accountId: row.id)
                    } else {
                        Text("Sign in to manage your vacation responder.")
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
            }
        } else {
            VStack(spacing: Space.s2) {
                Text(model.rows.isEmpty ? "No Accounts" : "No Account Selected")
                    .foregroundStyle(.secondary)
                errorLine
            }
            .padding(Space.s4)
        }
    }

    @ViewBuilder
    private var errorLine: some View {
        if let errorMessage = model.errorMessage {
            Label(errorMessage, systemImage: "exclamationmark.triangle")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}

/// The selected account's sub-tabs (founder, 2026-12-01, after another Mac mail app): its own settings, its
/// Inbox tabs, and its vacation responder, which was a top-level tab until then.
enum AccountSection: String, CaseIterable, Identifiable {
    case account
    case categories
    case vacation

    var id: String { rawValue }

    var title: String {
        switch self {
        case .account: "Account"
        case .categories: "Inbox Categories"
        case .vacation: "Vacation"
        }
    }
}

/// Everything for one account, edited in place (founder, 2026-11-04). Each control saves as it
/// changes; the Description saves on Return and when focus leaves it, through the same store write the
/// Account Added sheet's Continue uses.
private struct AccountDetailForm: View {
    let model: AccountsSettingsModel
    let row: AccountsSettingsModel.Row
    @Bindable var edited: AccountSetupModel
    /// `.account` or `.categories`: which sub-tab this form draws (`.vacation` is `VacationEditor`).
    let part: AccountSection
    let reset: () -> Void
    @FocusState private var descriptionFocused: Bool
    @Environment(\.accountColors) private var accountColors

    /// This account's sign-in-again is waiting on the browser.
    private var signingIn: Bool { model.signingInAgain == row.id }

    var body: some View {
        Form {
            if model.errorMessage != nil || edited.errorMessage != nil {
                Section {
                    ForEach([model.errorMessage, edited.errorMessage].compactMap { $0 }, id: \.self) { message in
                        Label(message, systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.secondary)
                    }
                }
            }

            if part == .categories {
                Section {
                    Toggle(isOn: saving(\.categorizedInbox)) {
                        Text("Categorized Inbox")
                        Text("Show some kinds of mail in tabs of their own. Everything else stays in the Inbox.")
                    }
                }
                // The tabs only while it is on (founder, 2026-12-04): four switches showing on under an
                // inbox that is not split read as on, and nothing said they belonged to it. Their own
                // section, named, so the hierarchy is visible. The choices are kept while hidden.
                if edited.categorizedInbox {
                Section("Tabs") {
                    // Only the four tabs that can split out. Primary is not listed: it is what the Inbox
                    // keeps, and a ticked Primary inside "these tabs" read as Primary being split out.
                    // One per row with Gmail's description (founder, 2026-12-01, after another Mac mail app), now
                    // that the sub-tab has the room.
                    ForEach(MailCategory.splittable, id: \.self) { category in
                        Toggle(isOn: Binding(
                            get: { edited.splitCategories.contains(category) },
                            set: { on in
                                edited.setSplit(category, on)
                                save()
                            })) {
                            Text(category.displayName)
                            Text(Self.categoryDetail(category))
                        }
                    }
                    // Switches on the right, as every other on/off in Settings is (founder, 2026-12-01).
                }
                }

            } else {
                // GRE-556: this account's own state, beside its address, from the same facts as the
                // mailbox's sidebar and status bar. The same line as the account's row in the list.
                Section {
                    LabeledContent {
                        HStack(spacing: Space.s2) {
                            if case .syncing = row.state {
                                ProgressView().controlSize(.small)
                            }
                            Text(row.state.line(signingIn: signingIn))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            if case .needsSignIn = row.state {
                                if signingIn {
                                    ProgressView().controlSize(.small)
                                    Button("Cancel") { model.cancelSignInAgain() }
                                } else {
                                    Button("Sign In Again…") { Task { await model.signInAgain(id: row.id) } }
                                }
                            }
                        }
                    } label: {
                        Text(row.address)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        if let explanation = row.state.explanation { Text(explanation) }
                    }
                }

                Section {
                    // The description under its name, as every setting's is (SettingsView's rule 1).
                    LabeledContent {
                        // A bordered box, so it reads as something to type in (founder, 2026-12-01: a bare
                        // trailing field looked like a value).
                        TextField("Description", text: $edited.nickname, prompt: Text(edited.address))
                            .labelsHidden()
                            .textFieldStyle(.roundedBorder)
                            // A grouped form right-aligns a field's text; a box you type in reads from
                            // the left (founder, 2026-12-01).
                            .multilineTextAlignment(.leading)
                            .frame(width: 240)
                            .focused($descriptionFocused)
                            .onSubmit { commitDescription() }
                    } label: {
                        Text("Description")
                        Text("Shown in the account picker and in Settings in place of the address.")
                    }
                }
                .onChange(of: descriptionFocused) { was, now in
                    if was && !now { commitDescription() }
                }

                // GRE-208: the color its rows, its popup dot and its From menu dot are drawn in.
                if let accountColors { Section { AccountColorRow(accountID: row.id, colors: accountColors) } }

                // This account's notifications (founder, 2026-12-01: per account, on the account list).
                AccountNotificationSection(model: model, row: row)

                // GRE-383: this account's Google services. Turning one on asks Google; off is local.
                Section("Google services") {
                    ForEach(ServiceCopy.required, id: \.title) { service in
                        LabeledContent {
                            Text("Required").foregroundStyle(.secondary)
                        } label: {
                            Text(service.title)
                            Text(service.detail)
                        }
                    }
                    ForEach(GoogleService.allCases, id: \.self) { service in
                        Toggle(isOn: serviceBinding(service)) {
                            Text(ServiceCopy.title(service))
                            Text(ServiceCopy.detail(service))
                            if let note = row.serviceNotes[service] { Text(note) }
                        }
                        .disabled(model.connecting[row.id]?.contains(service) ?? false)
                    }
                    // GRE-560: Google's page closed without answering leaves the switches waiting; Cancel is the
                    // way out.
                    if !(model.connecting[row.id]?.isEmpty ?? true) {
                        HStack {
                            ProgressView().controlSize(.small)
                            Text("Waiting for Google…").foregroundStyle(.secondary)
                            Spacer()
                            Button("Cancel") { model.cancelConnect(id: row.id) }
                        }
                    }
                }

                Section {
                    // Which Google client this account signs in through (`app/own-client-design.md`).
                    // One line in this section, not a section of its own: the tab must fit its height.
                    AccountClientRow(model: model, row: row)
                    // Founder, 2026-09-29: the way out for a local copy that has gone wrong, short of
                    // deleting folders by hand. Text, not a glyph: nothing about an icon says "redownload".
                    LabeledContent {
                        HStack(spacing: Space.s2) {
                            if model.resettingLocalCopy != nil {
                                ProgressView().controlSize(.small)
                            }
                            Button("Reset Local Copy…", action: reset)
                                .disabled(model.resetLocalCopy == nil || model.resettingLocalCopy != nil)
                                .help("Delete this account's mail on this Mac and download it again from Gmail")
                        }
                    } label: {
                        Text("Local copy")
                        Text("Deletes this account's mail on this Mac and downloads it again from Gmail. Nothing in Gmail changes.")
                        if let notice = model.resetNotice { Text(notice) }
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    /// Gmail's own description of each tab, so the choice says what it moves.
    static func categoryDetail(_ category: MailCategory) -> String {
        switch category {
        case .social: "Messages from social networks, media-sharing sites, dating services and other social websites."
        case .promotions: "Deals, offers and other marketing email."
        case .updates: "Automatic updates such as confirmations, receipts, bills and statements."
        case .forums: "Messages from online groups, discussion boards and mailing lists."
        case .primary: "Everything else."
        }
    }


    /// A binding that writes the draft and saves it at once.
    private func saving<T>(_ path: ReferenceWritableKeyPath<AccountSetupModel, T>) -> Binding<T> {
        Binding(get: { edited[keyPath: path] },
                set: { value in
                    edited[keyPath: path] = value
                    save()
                })
    }

    private func save() {
        let target = edited
        Task { await model.saveDetail(target) }
    }

    private func commitDescription() {
        let target = edited
        Task { await model.saveDetail(target, committingDescription: true) }
    }

    /// On or pending reads as on; a change asks the model for that one service on this account.
    private func serviceBinding(_ service: GoogleService) -> Binding<Bool> {
        let id = row.id
        return Binding(
            get: { row.services.contains(service) || (model.connecting[id]?.contains(service) ?? false) },
            set: { on in Task { await model.setService(service, on: on, id: id) } })
    }
}

/// One row: the title, the address beneath a nickname, and the account's state line (GRE-556), the
/// same line its detail shows beside the address. Internal so a test can render it: headless, the
/// pane's list (an AppKit table) does not draw.
struct AccountRow: View {
    let row: AccountsSettingsModel.Row
    /// This row's sign-in-again is waiting on the browser.
    let signingIn: Bool
    let signInAgain: () -> Void
    let cancel: () -> Void

    var body: some View {
        HStack(spacing: Space.s2) {
            VStack(alignment: .leading, spacing: 2) {
                Text(row.title).lineLimit(1)
                // GRE-384: with a nickname, the address stays visible beneath it.
                if row.title != row.address {
                    Text(row.address)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Text(row.state.line(signingIn: signingIn))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: Space.s2)
            if case .syncing = row.state {
                ProgressView().controlSize(.small)
            }
            // The fix, on the row it fixes (founder, 2026-09-29). While Google's page is open the
            // button becomes Cancel, for a consent tab that was closed.
            if case .needsSignIn = row.state {
                // Whole: the title beside it truncates instead (GRE-556 render, "Sign In Agai…").
                if signingIn {
                    ProgressView().controlSize(.small)
                    Button("Cancel", action: cancel).fixedSize()
                } else {
                    Button("Sign In Again…", action: signInAgain).fixedSize()
                }
            }
        }
        .padding(.vertical, 2)
        // A little in from the selection's edge, as the rows sit from its top and bottom.
        .padding(.horizontal, Space.s1)
        // As tall as the rows of the form beside it, as the other tabs' account lists are.
        .frame(minHeight: SettingsAccountListRow.minHeight - 8)
    }
}


/// Which Google client an account signs in through, and the way to move it (`app/own-client-design.md`).
/// Moving signs in again through the other client; the mailbox check keeps a wrong account out.
struct AccountClientRow: View {
    let model: AccountsSettingsModel
    let row: AccountsSettingsModel.Row
    @State private var step: OwnClientStepModel?

    private var usesOwn: Bool { model.ownClientIDs.contains(row.id) }

    var body: some View {
        LabeledContent {
                HStack(spacing: Space.s2) {
                    // While Google's page is open the button becomes Cancel, as on the account's row.
                    if model.switchingClient == row.id {
                        ProgressView().controlSize(.small)
                        Button("Cancel") { model.cancelSwitchClient() }
                    } else if usesOwn {
                        if model.hasBuiltInClient {
                            Button("Use Farnsworth Instead…") {
                                Task { await model.switchClient(id: row.id, to: nil) }
                            }
                            .disabled(model.switchingClient != nil)
                        }
                    } else {
                        Button("Use Your Personal Project…") { step = model.makeClientStep() }
                            .disabled(model.switchingClient != nil)
                    }
                }
        } label: {
            // Founder, 2026-12-08: "Google client", "Farnsworth's" and "Your own" were confusing.
            Text("Signs in through")
            Text(usesOwn ? "Your personal Google Cloud project." : "Farnsworth.")
        }
        .sheet(isPresented: Binding(get: { step != nil }, set: { if !$0 { step = nil } })) {
            if let step {
                VStack(alignment: .leading, spacing: Space.s4) {
                    Text("Use Your Personal Google Cloud Project").font(.headline)
                    Text("You sign in again through your project. Your mail stays on this Mac.")
                        .foregroundStyle(.secondary)
                    // No link back to ours: an account on ours already has nothing to go back to.
                    OwnClientStepView(step: step, showsBuiltInLink: false)
                    Text(ServiceCopy.gmailBoxes)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack {
                        Spacer()
                        Button("Cancel") { self.step = nil }
                            .keyboardShortcut(.cancelAction)
                        Button("Continue to Google") {
                            guard case .own(let client)? = step.choice() else { return }
                            self.step = nil
                            Task { await model.switchClient(id: row.id, to: client) }
                        }
                        .keyboardShortcut(.defaultAction)
                        .disabled(!step.isReady)
                    }
                }
                .padding(Space.s5)
                .frame(width: 420)
            }
        }
    }

}
