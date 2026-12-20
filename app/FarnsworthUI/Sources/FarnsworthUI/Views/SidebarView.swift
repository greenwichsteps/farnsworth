import SwiftUI
import MailStore

struct SidebarView: View {
    @Environment(\.palette) private var palette
    /// Which sidebar material the swatches sit on (GRE-407). The ground decides which way a colour
    /// too close to it has to move, so the rule cannot be applied without knowing the theme.
    @Environment(\.colorScheme) private var colorScheme
    let coordinator: MailboxCoordinator
    @State private var dropTarget: SidebarItem?   // the item a drag is currently hovering (GRE-374 highlight)
    /// Keyboard focus follows the click (GRE-472, founder report 2026-09-22).
    ///
    /// Giving the message list focus at launch left the sidebar unreachable by keyboard: arrows drove
    /// the list even straight after clicking a mailbox, so there was no way to walk the mailboxes at
    /// all. Before that change the sidebar only ever had focus because AppKit happened to pick it, so
    /// this is the half that was always missing rather than one the fix broke.
    ///
    /// Apple Mail is the reference: clicking a pane gives that pane the arrows. The value is shared
    /// with the message list and owned by `RootView`, so naming this pane necessarily un-names that
    /// one (see `MailboxPane`).
    var focusedPane: FocusState<MailboxPane?>.Binding

    var body: some View {
        // The account picker is the list's FIRST ROW (founder, 2026-12-04), above the Mailboxes section,
        // and scrolls away with it, as everything in Finder's and Mail's sidebars does. Pinned above the
        // list it needed either macOS 26's safe-area bar, which draws a divider line under it on a Retina
        // display (GRE-566's bar), or a hand-made fade, which hid that more of the list sat above. Nothing
        // to choose between with one account, so nothing is drawn (GRE-205). Go > accounts switches with
        // the picker scrolled away.
        sidebarList
        // The label sheets (Rename, Delete confirmation, New Label) used to be hosted here, as a
        // modifier over this VStack. Moved to `RootView` (GRE-513): this sidebar column can collapse
        // (auto-collapse below 760pt, or ⌃⌘S), and a modifier hosted on a view that can be unmounted
        // loses whatever sheet it was presenting along with it. The menu below only REQUESTS a dialog
        // now (`requestRenameLabel`/`requestDeleteLabel`/`beginCreatingLabel`); `RootView`'s
        // `LabelSheets` modifier is what actually presents it, off coordinator state that survives this
        // view going away entirely.
    }

    private var sidebarList: some View {
        List(selection: Binding(
            get: { coordinator.selection },
            set: { newValue in
                guard let item = newValue else { return }
                // The setter fires when the LIST writes, which is the user picking a row. A mailbox
                // reached from the Go menu or Go to Folder goes straight to the coordinator and does
                // not come through here, so a menu action correctly leaves focus where it was.
                focusedPane.wrappedValue = .sidebar
                Task { await coordinator.select(item: item) }
            }
        )) {
            if ScopePicker.isDrawn(known: coordinator.knownAccounts) {
                scopeMenu
            }
            ForEach(coordinator.sidebar.sections) { section in
                Section(section.title) {
                    if section.id == "labels" {
                        // Nested by "/" as Gmail's sidebar nests them (2026-11-24). The section's flat
                        // items are the same labels in this same order, for the Go menu and the rest.
                        ForEach(coordinator.sidebar.labelTree) { labelRow($0) }
                    } else {
                        ForEach(section.items, id: \.self) { item in
                            decoratedRow(item, title: item.displayName, badge: badge(item))
                        }
                    }
                }
            }
        }
        // No background and no scrollContentBackground override: macOS 27 runs sidebars to the
        // window's edges and paints the system material itself.
        //
        // Painting over it costs the vibrancy that makes the message list's selection spill faintly
        // into this column: measured at +31 blue-over-red beside the selected row with the material,
        // flat with a fill.
        //
        // Superseded but still true, and still load-bearing for the toolbar band beside this column:
        // on 2026-09-11 the sidebar went opaque because an NSVisualEffectView .behindWindow material
        // samples the desktop, so a translucent strip is never one colour (measured #FBF9F1 over a
        // cream document, #FAFAFA over a neutral one, and #DDDDDD for both .titlebar and .sidebar
        // materials). No flat token can track a surface that moves with the wallpaper, which is why
        // the toolbar band stays a flat opaque fill even now that the sidebar beside it is a material
        // again.
        //
        // That 2026-09-11 call to go opaque was correct for macOS 26's inset glass panel. It is
        // superseded by the macOS 27 change above, not wrong.
        .focused(focusedPane, equals: .sidebar)
        // A reserved strip, so it never covers the last mailbox or label (founder, 2026-11-10).
        .safeAreaInset(edge: .bottom, spacing: 0) {
            DownloadProgressFooter(progress: coordinator.backfillProgress, accounts: coordinator.knownAccounts,
                                   leadingInset: MailboxColumns.sidebarContentLeading)
        }
        .overlay(alignment: .bottom) { statusBar }
    }

    /// Which accounts the mailbox shows (GRE-205). A `Menu`, not a `Picker`: a `Picker` cannot keep the
    /// CURRENT choice as its own label the way this needs to, and the Move-to popover already in this
    /// app establishes the "current state as the trigger's label" shape a `Menu` gives for free.
    private var scopeMenu: some View {
        Menu {
            Button(ScopePicker.allTitle, systemImage: "tray.2") {
                Task { await coordinator.setScope(.all) }
            }
            .labelStyle(.titleAndIcon)
            Divider()
            ForEach(coordinator.knownAccounts, id: \.id) { account in
                // GRE-635: an account a Focus paused stays in the menu, marked in its title (macOS menus
                // draw only an item's first Text, so a second line or a muted color never shows).
                // Overridden or Show Anyway, it is still paused, so it stays marked. Choosing a paused
                // account asks first: `setScope` raises the question.
                // GRE-208: the account's color as the item's image; `AccountMenuLabel` asks macOS 27 to
                // draw it (GRE-742).
                Button {
                    Task { await coordinator.setScope(.account(account.id)) }
                } label: {
                    let color = coordinator.accountColors.colors[account.id]
                    AccountMenuLabel(ScopePicker.menuTitle(for: account.id, known: coordinator.knownAccounts,
                                                           pause: coordinator.focusPause),
                                     color: color, systemImage: color == nil ? "person.crop.circle" : nil)
                }
            }
        } label: {
            HStack(spacing: MailboxColumns.sidebarIconGap) {
                // Centred in the rows' icon slot, so its icon and title line up with theirs.
                Image(systemName: "person.crop.circle")
                    .frame(width: MailboxColumns.sidebarIconSlot)
                Text(ScopePicker.title(for: coordinator.scope, known: coordinator.knownAccounts))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 0)
                Image(systemName: "chevron.up.chevron.down")
                    .imageScale(.small)
                    .foregroundStyle(palette.textMuted.color)
                    .accessibilityHidden(true)
            }
            .font(DSFont.sans(FontSize.sm, weight: .medium))
            .foregroundStyle(palette.text.color)
            // `.buttonStyle(.plain)` hit-tests only what is drawn, so the gap the `Spacer` leaves between
            // the name and the chevron did not open the menu (founder, 2026-09-28). The whole row does.
            .contentShape(Rectangle())
        }
        // `.menuStyle(.borderlessButton)` centres its label inside whatever width the control is given
        // (founder screenshot: the picker rendered centred at the top of the sidebar). The first fix
        // reached for `.fixedSize()` to stop that, which worked for alignment and broke something else
        // review fix wave 2 found: `.fixedSize()` hands the control its full IDEAL width, so a native
        // control's own truncation (the one `testTheScopePickerStaysInsideTheNarrowestSidebar`'s ORIGINAL
        // doc comment already relied on) never gets a chance to run, and a long account address draws
        // 2705px past a 228pt column (measured).
        //
        // `.menuStyle(.button)` renders the trigger as a real `Button` rather than the centring
        // borderless-button chrome, and `.buttonStyle(.plain)` draws exactly the label view given with
        // no automatic layout of its own -- so this HStack's trailing `Spacer(minLength: 0)` is what
        // achieves left alignment now, the same shape as every other row in this file, and NOTHING here
        // fixes the control's width, so the `Text` truncates (`.lineLimit(1)`, `.truncationMode(.middle)`,
        // matching a Gmail-style long address) instead of demanding room for the whole string.
        //
        // `.buttonStyle(.plain)` also removes the leading bezel chrome the earlier `.borderlessButton`
        // control carried: `sidebarContentLeading` (16) now applies to this padding DIRECTLY, measured
        // by `testTheScopePickerAlignsWithTheSidebarRowIcons` landing within a point of the Inbox row's
        // own icon. The prior comment here recorded a separate literal 12 to compensate for that chrome;
        // it is gone with the chrome.
        //
        // The trailing chevron (scoped re-review) is a menu affordance: `.buttonStyle(.plain)` draws no
        // chrome of its own, so without it the control read as static text with nothing to say it opens
        // a menu. It sits INSIDE this same label, after the `Spacer`, so the `Text` above is what gives
        // way when the row is narrow (`.lineLimit`/`.truncationMode`) and the chevron never does.
        //
        // Not to rediscover: this looked like it broke the label's own rendering the first time it was
        // added -- `RowOverflowTests`' bitmap scan reported the icon and text as producing no ink at all,
        // consistently, leaving only the chevron detected. The label was rendering correctly the whole
        // time (confirmed by writing the same bitmap to a PNG and looking at it); the scan itself was
        // wrong. This control's own background, unlike the `List` below it, paints nothing off-screen
        // (`SidebarView`'s "No background" comment two screens down is exactly why), so it is genuinely
        // TRANSPARENT rather than merely dark, and the scan's plain `redComponent`/`greenComponent`/
        // `blueComponent` read ignored alpha entirely -- a fully transparent pixel and an opaque black
        // one compute the identical luma, which is indistinguishable from `palette.text.color`'s own
        // near-black value in light mode. The chevron's LIGHTER `textMuted` colour happened to clear that
        // accidental threshold while the icon and text did not, which is what made a real rendering look
        // like a real regression. Fixed at the root, in `inkBands`, by compositing over white before
        // computing luma; do not "fix" a future finding like this one by moving content out of the label
        // again, since the label itself was never the problem.
        .menuStyle(.button)
        .buttonStyle(.plain)
        // No padding of its own: as a list row, the row's inset puts its icon on the rows' icon column,
        // and the Mailboxes header's own top space separates the two (2026-12-04; it needed 16 pt
        // leading and a negative top while it sat above the list).
    }

    /// The transient status line, now `MailboxStatusBar` so the message list can host it too: the
    /// sidebar auto-collapses below 760pt and ⌃⌘S hides it, which used to cost only a confirmation
    /// and now would cost the Undo Send button. See `RootView` for the other placement.
    private var statusBar: some View {
        MailboxStatusBar(coordinator: coordinator, leadingInset: MailboxColumns.sidebarContentLeading)
    }


    /// One row as every section draws it: the tag the selection binds to, the badge, and the drop
    /// highlight.
    private func decoratedRow(_ item: SidebarItem, title: String, badge: Int) -> some View {
        sidebarRow(item, title: title)
            .tag(item)
            .badge(badge)   // 0 renders no badge
            // Drop-target highlight (GRE-374): match the shape + size of the native
            // sidebar SELECTION (an inset rounded pill), just a different colour, so it
            // reads as "drop here". nil when not targeted -> the normal selection shows.
            .listRowBackground(
                dropTarget == item
                    ? AnyView(RoundedRectangle(
                        cornerRadius: MailboxColumns.selectionCornerRadius,
                        style: .continuous)
                        .fill(palette.accent.color)
                        .padding(.horizontal, MailboxColumns.selectionInset)
                        .padding(.vertical, 1))
                    : nil
            )
    }

    /// A user label and, under a fold arrow, the labels nested in it, titled by their own part of the
    /// name ("2026 Lisbon" under "Travel"), as in Gmail. Folded, a parent's badge carries its whole
    /// subtree's unread (`SidebarModel.unreadCount(for:folded:)`). AnyView because it recurses.
    private func labelRow(_ node: LabelNode) -> AnyView {
        let item = SidebarItem.userLabel(node.label)
        guard !node.children.isEmpty else {
            return AnyView(decoratedRow(item, title: node.title,
                                        badge: coordinator.sidebar.unreadCount(for: node, folded: false)))
        }
        let open = !foldedLabels.contains(node.id)
        return AnyView(DisclosureGroup(isExpanded: Binding(
            get: { !foldedLabels.contains(node.id) },
            set: { setFolded(node.id, !$0) }
        )) {
            ForEach(node.children) { labelRow($0) }
        } label: {
            decoratedRow(item, title: node.title,
                         badge: coordinator.sidebar.unreadCount(for: node, folded: !open))
        })
    }

    /// Which parent labels are folded, by `UserLabel.id`, one per line. Presentation only, so it is
    /// kept on this Mac (A-001); Gmail's API has no fold state to sync. Unfolded unless folded here.
    @AppStorage("sidebarFoldedLabels") private var foldedStorage = ""
    private var foldedLabels: Set<String> { Set(foldedStorage.split(separator: "\n").map(String.init)) }
    private func setFolded(_ id: String, _ folded: Bool) {
        var ids = foldedLabels
        if folded { ids.insert(id) } else { ids.remove(id) }
        foldedStorage = ids.sorted().joined(separator: "\n")
    }

    /// A sidebar row. Only real drop targets (see `acceptsDrop`) attach a `.dropDestination`, so
    /// non-target items show NO drop cursor. The hovered target's full-row highlight comes from the
    /// `.listRowBackground` applied by the caller (driven by `dropTarget`).
    @ViewBuilder
    private func sidebarRow(_ item: SidebarItem, title: String) -> some View {
        let base = Label {
            Text(title)
        } icon: {
            // A user label is a DOT in its own Gmail colour; every mailbox keeps its own glyph
            // (founder decision, 2026-09-23, chosen from the rendered swatch sheets).
            //
            // The dot won over the tinted tag outline because a 1pt stroke cannot carry a colour: in
            // the sheets Mercury's outline read as grey in both themes. It is drawn at the same frame
            // as the glyph it replaces, so the row's layout does not move.
            //
            // The COST, measured and accepted rather than discovered later: the contrast rule lifts
            // any swatch that cannot be seen, and lifting every near-white to the same minimum
            // luminance necessarily lands them on the same colour. So Gmail's four palest greys are
            // one dot on the light sidebar, and its three darkest are one dot on the dark one. A chip
            // is the only treatment that escapes that, because there the fill may be any luminance
            // and the TEXT flips instead; a capsule per sidebar row was judged too heavy.
            if let swatch = swatch(for: item) {
                Image(systemName: "circle.fill")
                    .font(DSFont.sans(FontSize.xs))
                    .foregroundStyle(swatch.color)
            } else {
                SidebarGlyph(systemName: item.icon)
            }
        }
        // Another Mac mail app's own sidebar menu, minus what this app cannot honestly do yet (founder,
        // 2026-09-23, with their screenshot of it). Theirs is Mark All Messages as Read, Color,
        // Rename, Delete, Add to Favorites, Show in Sidebar, Hide from Message List, New Label.
        //
        // Favourites are not built (no issue yet) and Mark All as Read is a bulk write over an
        // arbitrary mailbox, which is its own slice. Everything else is here, on EVERY row, because
        // "New Label…" has to be reachable from a mailbox row too — creating the first user label
        // must not require already having one.
        let menued = base.contextMenu { menu(for: item) }
        if acceptsDrop(item) {
            menued.dropDestination(for: String.self) { payloads, _ in
                let targets = SidebarDrop.targets(payloads)
                guard !targets.isEmpty else { return false }
                // ONE call with the WHOLE batch, not one Task per target (label-polish item 1): a user
                // label refuses a drag mixing accounts as ONE decision with one status line, which a
                // per-target loop could not do -- see `MailboxCoordinator.applyDroppedTargets`.
                Task { await coordinator.applyDroppedTargets(targets, onto: item) }
                return true
            } isTargeted: { over in
                if over { dropTarget = item } else if dropTarget == item { dropTarget = nil }
            }
        } else {
            menued
        }
    }

    /// The sidebar's label menu. Only a USER label gets the management entries: Gmail refuses to
    /// rename, recolour or delete a system mailbox, so offering it would be offering nothing.
    @ViewBuilder
    private func menu(for item: SidebarItem) -> some View {
        // Every user label gets these now (GRE-511 Task 3): `LabelManaging` builds its OWN account's
        // Gmail API per call (`LiveLabels`), rather than one binding shared by every account, so acting
        // on a label reaches the account that actually owns it. Each action below passes `label.account`.
        if case .userLabel(let label) = item {
            Menu("Color") {
                ForEach(LabelPalette.all) { entry in
                    Button(entry.name) { Task { await coordinator.setLabelColour(label, background: entry.background) } }
                }
            }
            // GRE-513: only REQUESTS the dialog now. `RootView`'s `LabelSheets` modifier owns the
            // sheet and reads the pending label straight off the coordinator, so this button no longer
            // needs to seed a name field or hold anything itself.
            Button("Rename Label…") { coordinator.requestRenameLabel(label) }
            Button("Delete Label…", role: .destructive) { coordinator.requestDeleteLabel(label) }
            Divider()
            Menu("Show in Sidebar") {
                ForEach(LabelVisibility.InLabelList.allCases) { option in
                    Button(option.title) {
                        Task { await coordinator.setLabelVisibility(label, inLabelList: option) }
                    }
                }
            }
            Menu("Show on Messages") {
                ForEach(LabelVisibility.InMessageList.allCases) { option in
                    Button(option.title) {
                        Task { await coordinator.setLabelVisibility(label, inMessageList: option) }
                    }
                }
            }
            Divider()
            // Gmail's "Add sublabel" (2026-11-24): New Label, already nested under this one.
            Button("Add Sublabel…") { coordinator.beginCreatingLabel(applyingToSelection: false, under: label) }
        }
        Button("New Label…") {
            coordinator.beginCreatingLabel(applyingToSelection: false)
        }
    }

    /// Whether a sidebar item accepts a drop at all (GRE-374). Trash trashes; All Mail archives (remove
    /// INBOX); Inbox restores (add INBOX); Starred/Important and user labels apply that label. NOT drop
    /// targets: Sent, Drafts, Spam, Outbox, and categories. Recategorizing IS supported (via the row
    /// context menu, GRE-219): Gmail's modify DOES accept a `CATEGORY_*` add and it sticks (live-probed
    /// 2026-08-28 — the earlier "gets reverted" claim was the app's own optimistic-apply path, not an
    /// API limit). Categories are kept off drag-and-drop as a UX choice; making a category tab a drop
    /// target is a possible follow-up.
    ///
    /// What a drop DOES for a given item now lives on the coordinator
    /// (`MailboxCoordinator.applyDroppedTargets`, label-polish item 1), so a drag mixing accounts onto
    /// a user label can be refused as one decision over the whole batch rather than this view looping
    /// over targets one at a time. This function only says whether the row is a target in the first
    /// place, which is all `sidebarRow` needs to decide whether to attach `.dropDestination`.
    private func acceptsDrop(_ item: SidebarItem) -> Bool {
        switch item {
        case .systemLabel("TRASH", _), .allMail, .userLabel:
            return true
        case .systemLabel(let id, _):
            return id == "STARRED" || id == "IMPORTANT" || id == "INBOX"
        default:
            return false   // Sent/Drafts/Spam/Outbox/category
        }
    }

    /// The colour to draw a label's glyph in, or nil for everything that has none.
    ///
    /// Only USER labels: the system mailboxes carry no colour in Gmail (live-confirmed on this
    /// account, GRE-217), and inventing one for them would make Inbox look like a label.
    private func swatch(for item: SidebarItem) -> DSColor? {
        guard case .userLabel(let label) = item else { return nil }
        return LabelColor.swatch(for: coordinator.sidebar.colour(for: label),
                                 on: LabelColor.sidebarGround(dark: colorScheme == .dark))
    }

    /// Unread-thread badge for label-backed items; All Mail and Categories carry none. Sent carries
    /// none, as in Gmail. Drafts carries its TOTAL draft count, as Gmail does (GRE-537): a draft is
    /// never unread, so the unread count left it blank.
    private func badge(_ item: SidebarItem) -> Int {
        switch item {
        case .systemLabel(let id, _):
            if id == "SENT" { return 0 }
            if id == "DRAFT" { return coordinator.sidebar.draftCount }
            return coordinator.sidebar.unread[id] ?? 0
        case .userLabel(let label):
            return coordinator.sidebar.unreadCount(for: label)
        case .allMail, .category:
            return 0
        case .outbox:
            return coordinator.sidebar.outboxCount
        }
    }
}

/// Drop payloads to targets (GRE-448 §7.5). A row drags `MailTarget.transferString`; anything that does
/// not decode, such as text dragged in from another app, is ignored rather than guessed at.
enum SidebarDrop {
    static func targets(_ payloads: [String]) -> [MailTarget] {
        payloads.compactMap(MailTarget.init(transferString:))
    }
}

/// A mailbox's glyph in the sidebar: the accent, except on the selected row while the sidebar has focus, where
/// macOS paints the row in the accent itself and an accent glyph vanishes (founder, 2026-12-10: the selected
/// Inbox had no icon). There SwiftUI reports `.increased` background prominence, and the glyph takes the
/// selection's text color, as the message list's emphasized rows do (`MailListView.isEmphasized`). A user
/// label's color dot is not this view: it keeps its color on any row, as Finder's tag dots do.
struct SidebarGlyph: View {
    let systemName: String
    @Environment(\.backgroundProminence) private var prominence
    @Environment(\.palette) private var palette

    static func onSelection(_ prominence: BackgroundProminence) -> Bool { prominence == .increased }

    var body: some View {
        Image(systemName: systemName)
            .foregroundStyle(Self.onSelection(prominence) ? palette.onSelection.color : Color.accentColor)
    }
}
