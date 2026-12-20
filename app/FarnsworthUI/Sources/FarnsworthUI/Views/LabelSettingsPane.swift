import SwiftUI
import MailStore

/// Settings > Labels (GRE-192's UI, GRE-217's write half).
///
/// Create, rename, recolour, set visibility, delete. Every one of these has existed in the foundation
/// since July or August with no way to reach it.
struct LabelSettingsPane: View {
    @Environment(\.palette) private var palette
    @Environment(\.colorScheme) private var colorScheme
    let model: LabelSettingsModel
    /// The New Label sheet is up.
    @State private var creating = false
    @State private var renaming: LabelSettingsModel.Row?
    @State private var deleting: LabelSettingsModel.Row?

    var body: some View {
        // The account on the left, as Settings > Accounts (founder, 2026-11-10; was a pop-up, GRE-511).
        SettingsAccountColumns(accounts: model.accounts, selection: accountSelection) { detail }
    }

    private var detail: some View {
        VStack(spacing: 0) {
            Form {
                if model.rows.isEmpty {
                    Text("No labels yet. Labels you make here appear in Gmail too.")
                        .foregroundStyle(.secondary)
                } else {
                    // Nested as the sidebar draws them, each under its parent.
                    Section { ForEach(listed, id: \.row.id) { item in row(for: item.row, title: item.title, depth: item.depth) } }
                }
                // The mailbox's own New Label sheet, with Gmail's "Nest label under" (founder,
                // 2026-12-01: typing a slash to nest was unintuitive); placed as Filters' New Filter… is.
                Section {
                    Button("New Label…") { creating = true }
                        .disabled(model.isCreating)
                }
            }
            .formStyle(.grouped)
            .task { await model.load() }

            if let error = model.error {
                Divider()
                Label(error, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.secondary)
                    .font(DSFont.sans(FontSize.sm))
                    .padding(.horizontal, Space.s4)
                    .padding(.vertical, Space.s2)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        // A rename is a sheet rather than an inline field because the same validation has to run on
        // it, and a field that silently refuses to commit explains nothing.
        .sheet(item: $renaming) { row in
            SettingsRenameLabelSheet(row: row, model: model) { renaming = nil }
        }
        .sheet(isPresented: $creating) {
            SettingsNewLabelSheet(model: model) { creating = false }
        }
        // Gmail's `labels.delete` takes the label off every message it was on and nothing restores
        // that, so this asks. `.destructive` and the label's own name in the button, per the house
        // rule that a confirmation must say what it will do rather than "OK".
        .confirmationDialog("Delete this label?", isPresented: .init(
            get: { deleting != nil }, set: { if !$0 { deleting = nil } }
        ), presenting: deleting) { row in
            Button("Delete \(row.name)", role: .destructive) {
                Task { await model.delete(row); deleting = nil }
            }
            Button("Cancel", role: .cancel) { deleting = nil }
        } message: { row in
            Text("\(row.name) will be removed from every message that carries it, in Gmail too. "
                 + "This cannot be undone.")
        }
        // Switching accounts closes any sheet naming a specific row, the same way leaving the pane
        // does: `rename`/`setColour`/`setVisibility`/`delete` take the `Row` itself (GRE-511 Task 4
        // fix round 2), so a write started here still reaches the RIGHT account regardless -- this is
        // for the user, not correctness: renaming or deleting a row that is no longer even the one on
        // screen would be confusing to keep open.
        .onChange(of: model.accountId) { _, _ in
            renaming = nil
            deleting = nil
        }
    }

    /// The account this pane lists and writes (GRE-511 Task 4), labelled the way the rest of Settings
    /// names an account (`Account.title`: nickname, else address, else id) -- the same choice
    /// `ScopePicker` and the New Label sheet's own account picker already make.
    private var accountSelection: Binding<String?> {
        Binding(get: { model.accountId },
                set: { newValue in
                    guard let newValue, newValue != model.accountId else { return }
                    Task { await model.selectAccount(newValue) }
                })
    }

    @ViewBuilder
    private func row(for row: LabelSettingsModel.Row, title: String, depth: Int) -> some View {
        HStack(spacing: Space.s2) {
            colourWell(row)
                .padding(.leading, CGFloat(depth) * Space.s4)
            Text(title).lineLimit(1)
            Spacer(minLength: Space.s2)
            if model.isBusy(row) {
                ProgressView().controlSize(.small)
            }
            Menu {
                Button("Rename…") { renaming = row }
                Divider()
                Menu("Show in sidebar") {
                    ForEach(LabelVisibility.InLabelList.allCases) { option in
                        Button(option.title) {
                            Task {
                                await model.setVisibility(row, inLabelList: option,
                                                          inMessageList: row.inMessageList)
                            }
                        }
                    }
                }
                Menu("Show on messages") {
                    ForEach(LabelVisibility.InMessageList.allCases) { option in
                        Button(option.title) {
                            Task {
                                await model.setVisibility(row, inLabelList: row.inLabelList,
                                                          inMessageList: option)
                            }
                        }
                    }
                }
                Divider()
                Button("Delete…", role: .destructive) { deleting = row }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.button)
            .buttonStyle(.borderless)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel("Options for \(row.name)")
        }
        .disabled(model.isBusy(row))
    }

    /// The swatch, opening Gmail's palette.
    ///
    /// A palette and not a colour picker, and that is Gmail's constraint rather than a simplification:
    /// `users.labels.update` answers any colour outside its own set with a 400, so a well would offer
    /// the user something that cannot be saved. See `LabelPalette`.
    private func colourWell(_ row: LabelSettingsModel.Row) -> some View {
        Menu {
            ForEach(LabelPalette.all) { entry in
                Button(entry.name) { Task { await model.setColour(row, background: entry.background) } }
            }
        } label: {
            let drawn = LabelColor.parse(row.background).map {
                LabelColor.chip($0, on: LabelColor.listGround(dark: colorScheme == .dark))
            }
            RoundedRectangle(cornerRadius: 4)
                .fill(drawn?.fill.color ?? palette.border.color)
                .overlay(RoundedRectangle(cornerRadius: 4)
                    .strokeBorder(drawn?.text.color ?? palette.textMuted.color, lineWidth: 1))
                .frame(width: 22, height: 14)
        }
        .menuStyle(.button)
        .buttonStyle(.borderless)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Color")
        .accessibilityLabel("Color for \(row.name)")
    }

    /// The rows in tree order, each with the title and depth the sidebar gives it.
    private var listed: [(row: LabelSettingsModel.Row, title: String, depth: Int)] {
        let byID = Dictionary(model.rows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        func walk(_ nodes: [LabelNode], _ depth: Int) -> [(row: LabelSettingsModel.Row, title: String, depth: Int)] {
            nodes.flatMap { node -> [(row: LabelSettingsModel.Row, title: String, depth: Int)] in
                let here = byID[node.label.labelID].map { [(row: $0, title: node.title, depth: depth)] } ?? []
                return here + walk(node.children, depth + 1)
            }
        }
        return walk(model.tree, 0)
    }
}

/// Settings > Labels' New Label: the mailbox's sheet (`labelNameSheet`), name and "Nest label under".
private struct SettingsNewLabelSheet: View {
    let model: LabelSettingsModel
    let done: @MainActor @Sendable () -> Void
    @State private var name = ""
    @State private var parent: UserLabel?

    var body: some View {
        let fullName = LabelNesting.name(name, under: parent)
        labelNameSheet(title: "New label", confirm: "Create", name: $name,
                       problem: model.problem(with: fullName), accessory: EmptyView(),
                       parent: $parent,
                       parentChoices: LabelNesting.parentChoices(account: model.accountId, in: model.tree),
                       commit: { Task { await model.create(name: fullName) } },
                       dismiss: done)
    }
}

/// Settings > Labels' Rename: the label's own part of the name and the label it sits under, so moving
/// it is choosing another parent. Its state is built from the row, never left over from another sheet
/// (GRE-513's lesson, `RenameLabelSheetContent`).
private struct SettingsRenameLabelSheet: View {
    let row: LabelSettingsModel.Row
    let model: LabelSettingsModel
    let done: @MainActor @Sendable () -> Void
    @State private var name: String
    @State private var parent: UserLabel?

    init(row: LabelSettingsModel.Row, model: LabelSettingsModel, done: @escaping @MainActor @Sendable () -> Void) {
        self.row = row
        self.model = model
        self.done = done
        let parts = LabelNesting.parts(of: model.userLabel(row), in: model.tree)
        _name = State(initialValue: parts.name)
        _parent = State(initialValue: parts.parent)
    }

    var body: some View {
        let fullName = LabelNesting.name(name, under: parent)
        labelNameSheet(title: "Rename label", confirm: "Rename", name: $name,
                       problem: model.problem(with: fullName, renaming: row.id), accessory: EmptyView(),
                       parent: $parent,
                       parentChoices: LabelNesting.parentChoices(account: row.accountId, in: model.tree,
                                                                 excluding: model.userLabel(row)),
                       commit: { Task { await model.rename(row, to: fullName) } },
                       dismiss: done)
    }
}
