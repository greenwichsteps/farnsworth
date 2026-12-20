import SwiftUI
import MailStore

/// Settings > Filters (GRE-203's UI half).
///
/// Gmail's server-side filters, which run on Google's side whether or not this app is open — the
/// "Gmail API done right" capability an IMAP client structurally cannot offer, built in July and
/// reachable only from the CLI until now.
struct FilterSettingsPane: View {
    let model: FilterSettingsModel
    @State private var editing: MailFilterSpec?
    /// The Settings window coming to the front. The filters live in Gmail and change elsewhere (a Block
    /// in the mailbox, Gmail web), so the pane reads them again then (live, 2026-11-09: a block made in
    /// the mailbox stayed invisible here, "No filters yet", until a relaunch).
    @Environment(\.appearsActive) private var appearsActive
    @State private var deleting: MailFilterSpec?
    /// A new filter is a spec with no id, so one piece of state drives both sheets.
    @State private var isNew = false

    /// Reads Gmail again, but not over a save in flight or a filter open for editing, which the read
    /// would otherwise race (`FilterSettingsModel.reload` already drops a superseded read).
    private func refresh() async {
        guard !model.busy, editing == nil else { return }
        await model.load()
    }

    var body: some View {
        // The account on the left, as Settings > Accounts (founder, 2026-11-10; was a pop-up, GRE-511).
        SettingsAccountColumns(accounts: model.accounts, selection: accountSelection) { detail }
    }

    private var detail: some View {
        VStack(spacing: 0) {
            Form {
                // GRE-577: blocks are filters too, but listed by address with Unblock, and not again
                // among the filters below.
                if !model.blockedSenders.isEmpty {
                    Section("Blocked Senders") {
                        ForEach(model.blockedSenders) { spec in BlockedSenderRow(spec: spec, model: model) }
                    }
                }
                Section {
                    if model.isLoading && !model.hasLoaded {
                        HStack(spacing: Space.s2) {
                            ProgressView().controlSize(.small)
                            Text("Reading your filters from Gmail…").foregroundStyle(.secondary)
                        }
                    } else if model.showsEmptyState {
                        Text("No filters yet. A filter runs on Gmail's side, so it works whether or "
                             + "not Farnsworth is open.")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(model.filters) { filter in row(filter) }
                    }
                }
                Section {
                    // GRE-511 Task 2: a filter being composed belongs to the pane's account.
                    Button("New Filter…") { editing = MailFilterSpec(accountId: model.accountId); isNew = true }
                        .disabled(model.busy)
                }
            }
            .formStyle(.grouped)
            // One trigger: on appearing, and again each time the window becomes active. A newer run
            // cancels the one before it, and the model drops a cancelled read.
            .task(id: appearsActive) { if appearsActive { await refresh() } }

            if let error = model.error {
                Divider()
                HStack(spacing: Space.s2) {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.secondary)
                        .font(DSFont.sans(FontSize.sm))
                    Spacer(minLength: Space.s2)
                    // Retry re-LISTS, full stop -- exactly right for a failed list, and exactly wrong
                    // for a failed save/create/delete (GRE-514 final review item 1): a write failure's
                    // own message is already final (the trailing reload already ran and its error still
                    // stood), and a Retry here would just re-list, which can succeed on its own and
                    // clear the error -- reading as "fixed" when the write itself was never retried and
                    // never happened. Shown only when `errorSource` says the CURRENT error came from
                    // listing. `isLoading` (GRE-514 fix round 1) disables this while a reload -- Retry's
                    // own, or an account switch's -- is already in flight; `busy` alone only covered a
                    // write in progress.
                    if model.errorSource == .list {
                        Button("Retry") { Task { await model.retry() } }
                            .disabled(model.busy || model.isLoading)
                    }
                }
                .padding(.horizontal, Space.s4).padding(.vertical, Space.s2)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .sheet(item: $editing) { spec in
            FilterEditor(spec: spec, labelNames: model.labelNames, isNew: isNew) { edited in
                Task { isNew ? await model.create(edited) : await model.save(edited) }
                editing = nil
            } cancel: {
                editing = nil
            }
        }
        // Gmail's filters.delete is immediate and there is no undo, so this asks. The message repeats
        // what the filter does, because a list of filters all reading "Mail from ..." is easy to
        // mis-click.
        .confirmationDialog("Delete this filter?", isPresented: Binding(
            get: { deleting != nil }, set: { if !$0 { deleting = nil } }
        ), presenting: deleting) { spec in
            Button("Delete Filter", role: .destructive) {
                Task { await model.delete(spec) }
                deleting = nil
            }
            Button("Cancel", role: .cancel) { deleting = nil }
        } message: { spec in
            Text(FilterSummary.describe(spec, labelNames: model.labelNames))
        }
        // Switching accounts closes the create/edit sheet and the delete confirmation, the same way
        // leaving the pane does: both name a specific filter, and a filter listed from the old account
        // must not be created or deleted against the newly picked one.
        .onChange(of: model.accountId) { _, _ in
            editing = nil
            deleting = nil
        }
    }

    /// The account this pane lists and writes (GRE-511 Task 4), labelled the way the rest of Settings
    /// names an account -- see `LabelSettingsPane.accountSelection`.
    private var accountSelection: Binding<String?> {
        Binding(get: { model.accountId },
                set: { newValue in
                    guard let newValue, newValue != model.accountId else { return }
                    Task { await model.selectAccount(newValue) }
                })
    }

    @ViewBuilder
    private func row(_ filter: MailFilterSpec) -> some View {
        // The summary as the row's name and Gmail-only extras under it (SettingsView's rule 1).
        LabeledContent {
            Menu {
                // Not for a filter with an action the API does not show (review I2): Delete stays.
                if filter.isEditableHere {
                    Button("Edit…") { editing = filter; isNew = false }
                }
                Button("Delete…", role: .destructive) { deleting = filter }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.button).buttonStyle(.borderless).menuIndicator(.hidden).fixedSize()
            .accessibilityLabel("Options for this filter")
        } label: {
            Text(FilterSummary.describe(filter, labelNames: model.labelNames))
            // Said rather than silently round-tripped: this pane preserves these on save but cannot
            // show or change them, and a filter that quietly does more than it says is worse than one
            // that admits it.
            if let note = FilterSummary.gmailOnlyNote(filter) { Text(note) }
        }
        .disabled(model.busy)
    }
}

/// Creating or editing one filter. Gmail's own filter dialog, in its order: what to match, then what
/// to do.
private struct FilterEditor: View {
    @State var spec: MailFilterSpec
    let labelNames: [String: String]
    let isNew: Bool
    let save: (MailFilterSpec) -> Void
    let cancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Form {
                Section("When a message arrives that matches") {
                    LabeledContent("From") { TextField("", text: $spec.from) }
                    LabeledContent("To") { TextField("", text: $spec.to) }
                    LabeledContent("Subject") { TextField("", text: $spec.subject) }
                    LabeledContent("Has the words") { TextField("", text: $spec.hasWords) }
                    LabeledContent("Doesn't have") { TextField("", text: $spec.doesNotHave) }
                    Toggle("Has an attachment", isOn: $spec.hasAttachment)
                }
                Section("Do this") {
                    ForEach(FilterAction.allCases) { action in
                        Toggle(action.title, isOn: Binding(
                            get: { action.isOn(in: spec) },
                            set: { spec = action.set($0, in: spec) }
                        ))
                    }
                    Picker("Apply label", selection: Binding(
                        get: { spec.appliedLabelId ?? "" },
                        set: { spec = spec.settingAppliedLabel($0.isEmpty ? nil : $0) }
                    )) {
                        Text("None").tag("")
                        ForEach(labelNames.sorted { $0.value < $1.value }, id: \.key) { id, name in
                            Text(name).tag(id)
                        }
                    }
                }
            }
            .formStyle(.grouped)
            Divider()
            HStack {
                // Gmail refuses a filter with no criteria and one with no action does nothing, so the
                // button says why rather than failing on save.
                if !spec.isComplete {
                    Text("A filter needs something to match and something to do.")
                        .font(DSFont.sans(FontSize.sm)).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Cancel") { cancel() }
                Button(isNew ? "Create Filter" : "Save") { save(spec) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!spec.isComplete)
            }
            .padding(.horizontal, Space.s4).padding(.vertical, Space.s3)
        }
        .frame(width: 460, height: 540)
    }
}

/// One blocked sender in Settings > Filters (GRE-577): the address, what blocking it does, and Unblock.
/// No confirmation: unblocking restores, and mail already in Trash stays there.
struct BlockedSenderRow: View {
    let spec: MailFilterSpec
    let model: FilterSettingsModel

    var body: some View {
        LabeledContent {
            Button("Unblock") { Task { await model.unblock(spec) } }
                .fixedSize()
        } label: {
            Text(BlockFilter.address(of: spec) ?? spec.from)
                .lineLimit(1)
                .truncationMode(.middle)
            Text("Their mail goes to Trash.")
        }
        .disabled(model.busy)
    }
}
