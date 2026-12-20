import SwiftUI

/// The window's single toolbar row (GRE-432), replacing the strip that used to sit inside the reading
/// pane. Matches another Mac mail app and Apple Mail: compose at the leading edge, the mailbox name and count
/// over the list, grouped action pills over the reading pane, search anchored right.
///
/// Two consequences of moving these OUT of the detail column, both deliberate:
///
///  - the reading pane no longer has to be wide enough for seven non-compressing controls, which is
///    what pinned `MailboxColumns.detailMin` at 400 and put the window's floor at 621 (GRE-428/431);
///  - macOS owns overflow now, so a narrow window collapses items into its own chevron rather than
///    shearing the leading button off the pane edge.
///
/// NO keyboard accelerator is declared here. Every one lives in `MailboxMenuCommands`, because an
/// accelerator has to be in the responder chain to fire and a toolbar item macOS has collapsed into
/// the overflow chevron may not be — the same defect that made ⇧⌘J dead when it lived inside a closed
/// Menu (GRE-183). The `.help` strings still name each shortcut.
///
/// What each control OFFERS comes from `MailboxActionAvailability`, shared with the menu bar so the
/// two cannot disagree about when an action applies or what it is called. Note the toolbar does not
/// consult `isModalPresented`: a sheet already blocks toolbar clicks, so gating here would only grey
/// the pills out while composing without preventing anything.
struct MailboxToolbar: ToolbarContent {
    let coordinator: MailboxCoordinator
    let palette: Palette
    let title: MailboxTitle

    private var actions: MailboxActionAvailability { .init(coordinator) }
    /// Reply/reply-all/forward act on the thread's NEWEST message (the GRE-197 ruling); it is nil
    /// until the reading pane has loaded, which is not the same as nothing being selected.
    private var newestID: String? { actions.newestMessageID }
    /// Which account `newestID` belongs to (fix round 1 on GRE-205 Task 8), read alongside it so
    /// `ComposeModel.Intent` can be built without a second lookup or a guess.
    private var newestAccountId: String? { actions.newestMessageAccountId }
    private var labels: [UserLabel] {
        MoveDestinations.applicable(coordinator.sidebar.userLabels, viewing: coordinator.selection)
    }

    var body: some ToolbarContent {
        // Built ONCE per body: `actions` is a computed property that reads the selection's rows, and each
        // of the ~10 reads below used to rebuild it (perf P7). This local shadows the property.
        let actions = self.actions
        // Compose sits with the title rather than over the sidebar. Another Mac mail app puts it over the
        // sidebar, and I could not: SwiftUI pools every `.navigation` item into one region regardless
        // of which column's view declares it, so declaring this on `SidebarView` moved nothing and
        // additionally re-fused the two action pills. Left adjacent to the title, which reads fine.
        // No pill behind the mailbox name — macOS 26 gives every toolbar item the shared glass
        // background by default, and both references render the title as plain text. Compose keeps its
        // own pill, which also splits the two apart the way Apple Mail has them.
        // `sharedBackgroundVisibility` is a ToolbarContent modifier, not a View one, so it goes on the
        // ITEM; and it is 26-only, hence the branch rather than a `.modifier`.
        if #available(macOS 26.0, *) {
            ToolbarItem(placement: .navigation) { titleContent }
                .sharedBackgroundVisibility(.hidden)
        } else {
            ToolbarItem(placement: .navigation) { titleContent }
        }
        // Each pill is ONE toolbar item holding its own HStack, not a ToolbarItemGroup of separate
        // items. Two reasons. The separators Mail and another Mac mail app draw between glyphs have to be
        // vertical hairlines inside a row — a `Divider()` handed to a ToolbarItemGroup is laid out as
        // an independent item, renders HORIZONTALLY, and eats enough width to push half the toolbar
        // into the overflow chevron (observed). And a group that collapses as a unit is better
        // behaviour anyway: triage goes to overflow together rather than losing Archive first.
        // Compose sits immediately left of the triage group, in its own, as Apple Mail has it.
        ToolbarItem {
            // From the viewed account (GRE-512). Disabled only when no account exists at all.
            let account = coordinator.newMessageDefaultAccount
            Button {
                if let account { coordinator.compose(.new(to: "", accountId: account)) }
            } label: {
                Label("New Message", systemImage: "square.and.pencil")
            }
            .help("New Message (⌘N)")
            .disabled(account == nil)
        }
        // GRE-204. Beside the title rather than in the action group: it changes what you are LOOKING
        // at, not what happens to the mail, and grouping it with Archive and Trash would say otherwise.
        ToolbarItem {
            Menu {
                Picker("Show", selection: Binding(
                    get: { coordinator.list.filter },
                    set: { new in Task { await coordinator.setListFilter(new) } })) {
                    ForEach(ListFilter.allCases) { option in
                        Text(option.title).tag(option)
                    }
                }
                .pickerStyle(.inline)
            } label: {
                Label("Filter", systemImage: coordinator.list.filter.systemImage)
            }
            .help(coordinator.list.filter.shortTitle.map { "Showing \($0.lowercased()) only" }
                    ?? "Filter this mailbox")
        }
        // Search only this mailbox, as Apple Mail's button beside its title (founder, 2026-11-05). It
        // replaced a scope row under the toolbar: SwiftUI's `.searchScopes` opens a second toolbar row
        // whenever the field is focused, and an EMPTY one in All Mail. Shown only while searching
        // somewhere a scope means something; the title says which way it is set.
        if coordinator.isSearching && coordinator.canScopeSearch {
            ToolbarItem {
                let mailbox = ScopedSearch.title(for: .currentMailbox, mailbox: coordinator.selection)
                Toggle(isOn: Binding(get: { coordinator.searchScope == .currentMailbox },
                                     set: { coordinator.searchScope = $0 ? .currentMailbox : .allMail })) {
                    // `target` (founder, 2026-11-05): a folder did not say it, and words read as a
                    // description of the search rather than a button. The on state is the highlight.
                    Label("Search Only in \(mailbox)", systemImage: "target")
                }
                .toggleStyle(.button)
                .help(coordinator.searchScope == .currentMailbox
                      ? "Searching only in \(mailbox). Click to search all mail."
                      : "Search only in \(mailbox)")
            }
        }
        if #available(macOS 26.0, *) { ToolbarSpacer(.fixed) }
        // EVERY action is its own toolbar item, inside a group. The previous cut packed each pill into
        // ONE item holding an HStack, to get vertical hairlines between the glyphs — and that cost far
        // more than it bought. macOS cannot measure or enumerate the children of a custom item, so it
        // collapsed the whole row into the overflow chevron with most of the window still empty, and
        // the chevron's menu could then only list two of the eight actions. Individual items let the
        // system do its own measuring, overflow only what genuinely does not fit, and put everything
        // else in the menu. The separators are not worth a toolbar that stops working.
        ToolbarItemGroup {
            // Every button here acts on the SELECTION, which is one row in the ordinary case and
            // several after a ⌘-click (GRE-194). One call per action rather than a branch per action:
            // a surface that chose between a single and a bulk dispatch at each button is a surface
            // with N chances to wire the wrong one.
            action("archivebox", "Archive", "⌃⌘A") {
                await coordinator.archiveSelection()
            }
            .disabled(!actions.canArchive)
            // Captured ONCE, like `spamAction` below: caption and dispatch both come from `binAction`,
            // so a toolbar rendered before a background sync moved the thread cannot trash something
            // it offered to restore (GRE-481).
            let binAction = actions.trashAction
            action(binAction.label.icon, binAction.label.title, "⌘⌫") {
                await coordinator.perform(binAction)
            }
            .disabled(!actions.canTriage)
            // Captured once, for the same reason as `binAction`: the caption and the write both come
            // from this value, so they cannot disagree however stale the toolbar is.
            let readAction = actions.readAction
            action(readAction.label.icon, readAction.label.title, "⇧⌘U") {
                await coordinator.perform(readAction)
            }
            .disabled(!actions.canTriage)
            // Hidden, not disabled, in Trash/Spam/Sent (GRE-392). A greyed control still claims the
            // action exists there.
            if actions.canMoveTo { MoveToButton(coordinator: coordinator) }
            labelMenu.disabled(!actions.canTriage)
        }
        if #available(macOS 26.0, *) { ToolbarSpacer(.fixed) }
        ToolbarItemGroup {
            syncAction("arrowshape.turn.up.left", "Reply", "⌘R") {
                if let id = newestID, let accountId = newestAccountId {
                    coordinator.compose(.reply(parentID: id, accountId: accountId))
                }
            }
            .disabled(!actions.canReply)
            syncAction("arrowshape.turn.up.left.2", "Reply All", "⇧⌘R") {
                if let id = newestID, let accountId = newestAccountId {
                    coordinator.compose(.replyAll(parentID: id, accountId: accountId))
                }
            }
            .disabled(!actions.canReply)
            syncAction("arrowshape.turn.up.right", "Forward", "⇧⌘F") {
                if let id = newestID, let accountId = newestAccountId {
                    coordinator.compose(.forward(parentID: id, accountId: accountId))
                }
            }
            .disabled(!actions.canReply)
        }
    }

    private var titleContent: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(title.name)
                .font(DSFont.sans(FontSize.base, weight: .semibold))
                .foregroundStyle(palette.text.color)
            Text(title.detail)
                .font(DSFont.sans(FontSize.xs))
                .foregroundStyle(palette.textMuted.color)
        }
        .fixedSize()
        .padding(.leading, Self.titleLeadingInset)
    }

    /// Moves the mailbox title in line with the list rows' content (`MailboxColumns.listContentLeading`,
    /// the unread-dot column), as another Mac mail app lines its title up (GRE-539, founder 2026-11-02: "Inbox"
    /// sat almost on the column's edge). AppKit places a `.navigation` item itself, so this was MEASURED
    /// on the running app (a window capture at 2x): the title's ink began 5.5 pt in from the list column
    /// against the rows' 16. A headless render has no real toolbar, so only a live capture can re-check it.
    static let titleLeadingInset: CGFloat = 10

    /// Apply a label WITHOUT moving. The distinction another Mac mail app draws with its folder and tag glyphs,
    /// and one this app already had in two places: `moveTo` applies a label and removes INBOX, while
    /// `applyLabel` is purely additive — the thread keeps its mailbox. Until now the additive form was
    /// reachable only by dragging onto a sidebar label (GRE-374) or via the context menu.
    private var labelMenu: some View {
        Menu {
            if labels.isEmpty {
                Text("No labels")
            } else {
                ForEach(labels) { label in
                    Button(label.displayName, systemImage: "tag") {
                        Task { await coordinator.applyLabelToSelection(label) }
                    }
                }
            }
            Divider()
            // Reachable here as well as from the sidebar, because someone opening this menu is
            // labelling the mail in front of them (founder, 2026-09-23). It applies the new label immediately for the same reason.
            //
            // It cannot offer to create a label from text typed into a filter field: this control is a
            // `Menu`, which cannot hold a text field, and that
            // means rebuilding it as a popover the way `MoveToPopover` already is.
            Button("New Label…", systemImage: "plus") {
                coordinator.beginCreatingLabel(applyingToSelection: true)
            }
        } label: {
            Label("Label", systemImage: "tag")
        }
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Label")
    }

    /// `Label`, never a bare `Image`. In the toolbar macOS renders it icon-only either way, but a bare
    /// Image has no title — so every action that macOS collapsed into the overflow chevron appeared
    /// there as an unlabelled icon, and VoiceOver announced it unnamed. Founder screenshot, 2026-09-11.
    private func action(_ icon: String, _ title: String, _ key: String,
                        _ run: @escaping () async -> Void) -> some View {
        Button { Task { await run() } } label: { Label(title, systemImage: icon) }
            .help("\(title) (\(key))")
    }

    private func syncAction(_ icon: String, _ title: String, _ key: String,
                            _ run: @escaping () -> Void) -> some View {
        Button(action: run) { Label(title, systemImage: icon) }
            .help("\(title) (\(key))")
    }
}

