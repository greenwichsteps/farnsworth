import SwiftUI
import AppKit      // NSColor.selectedContentBackgroundColor (self-drawn selection background)
import MailStore   // MailCategory (GRE-219 recategorize menu)

struct MailListView: View {
    @Environment(\.palette) private var palette
    // Window active state: when the app is inactive, the selection background greys (and the row text
    // reverts to normal), matching native macOS. Since our own listRowBackground now covers the native
    // highlight, we reproduce its focus-adaptive colour here rather than getting it for free.
    /// `appearsActive`, not the deprecated `controlActiveState` (GRE-471). Both are available at our
    /// macOS 14 floor; the old one is deprecated on 27, and it carried three cases where only the
    /// active/inactive distinction was ever read.
    @Environment(\.appearsActive) private var appearsActive
    let coordinator: MailboxCoordinator
    /// GRE-472: the message list takes keyboard focus once, so arrows walk the mail on launch without
    /// a click. `ListFocusPolicy` holds the "once, and only with rows" rule; this is just the wiring.
    ///
    /// Note this is `@FocusState` on the LIST. It does not go near `focusedSceneValue(\.mailbox,)` in
    /// `RootView`, which is menu-command plumbing rather than keyboard focus: GRE-440 lesson 3 is that
    /// the plain `focusedValue` is scoped to whoever holds focus and was nil in practice, which
    /// rendered the Go menu empty.
    var focusedPane: FocusState<MailboxPane?>.Binding
    /// Hands focus back to a list rebuilt for another mailbox (`ListRebuildFocus`).
    @State private var rebuildFocus = ListRebuildFocus()

    private var selectionBackground: Color {
        !appearsActive
            ? Color(nsColor: .unemphasizedSelectedContentBackgroundColor)   // greyed when app inactive
            : Color(nsColor: .selectedContentBackgroundColor)               // emphasised blue when active
    }

    private func swipeButton(_ kind: RowHoverActions.Kind, row: MailRow) -> some View {
        let label = RowHoverActions.label(kind)
        return Button { Task { await RowHoverActions.perform(kind, on: row.id, coordinator: coordinator) } } label: {
            Label(label.title, systemImage: label.icon)
        }
    }

    var body: some View {
        // GRE-635: every account paused by a Focus (and no Show Anyway yet). There may be no scope popup
        // to override from (it is drawn only with more than one account), so the list itself says why it
        // is empty, IN PLACE of the list, not over it, so no row is left behind to take the keyboard.
        if coordinator.everyAccountPaused {
            EmptyStateView(message: FocusPausedCopy.everyAccountMessage, systemImage: "moon",
                           actionTitle: FocusPausedCopy.showAnyway) {
                Task { await coordinator.showPausedAnyway() }
            }
        } else {
            list
        }
    }

    private var list: some View {
        // Read once for every row's swipe actions, not once per row.
        let mailbox = coordinator.selection
        return List(coordinator.list.rows, selection: Binding(
            get: { coordinator.selectedTargets },
            set: { newValue in
                // A `Set` binding is what makes the List multi-selectable at all (GRE-194); ⌘-click and
                // ⇧-click are then AppKit's, not ours.
                //
                // A macOS List reports the empty selection BOTH on a genuine deselect (click into empty
                // list space) and transiently while MOVING selection A->B. Route it through
                // requestDeselectFromList, which defers the clear one hop so the A->B case's following
                // selection cancels it; a genuine deselect reverts the row (fixing the white-on-white
                // "disappeared card").
                guard !newValue.isEmpty else { coordinator.requestDeselectFromList(); return }
                // GRE-397: flip the selection SYNCHRONOUSLY (in the same turn as the click / native
                // selection background), THEN load content async. Deferring the flip into the async load
                // lagged the row text grey->white by a frame behind the blue background (flicker).
                // Focus follows the click, the other half of the sidebar's rule. Without it the
                // sidebar kept the arrows after the user had clicked a message.
                focusedPane.wrappedValue = .list
                coordinator.selectFromList(newValue)
                // Only a SINGLE selection opens anything. Several rows have no one conversation to
                // show, and `selectFromList` has already cleared the pane for that case.
                if let one = coordinator.selectedTarget {
                    Task { await coordinator.loadOpened(one) }
                }
            }
        )) { row in
            MailRowView(row: row, coordinator: coordinator)
                .tag(row.id)
                // Swipe left to archive, right to mark read or unread (founder, 2026-11-24), on THIS
                // row, as the hover buttons act; a full swipe completes it, as in Apple Mail.
                .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                    if let kind = RowSwipeActions.left(row: row, mailbox: mailbox) {
                        swipeButton(kind, row: row).tint(.purple)
                    }
                }
                .swipeActions(edge: .leading, allowsFullSwipe: true) {
                    if let kind = RowSwipeActions.right(row: row, mailbox: mailbox) {
                        swipeButton(kind, row: row).tint(.blue)
                    }
                }
                // GRE-374. The payload says whether it is a thread or a message (GRE-448), so a drop acts
                // at the level the row shows; `SidebarDrop` decodes it.
                .draggable(row.id.transferString)
                // Paging (founder-approved 2026-09-28): a row among the last few asks for the next
                // page as it appears. The set is read in the action, not the body, so rows do not
                // re-render when it changes; `loadMore` decides whether there is a page to load.
                .onAppear {
                    guard coordinator.list.loadMoreTriggerIDs.contains(row.id) else { return }
                    Task { await coordinator.loadMore() }
                }
                // Selection background is drawn HERE (from selectedTargets), not left to the native List
                // highlight, so the row's background and its onSelection (white) foreground always share
                // one source of truth and can never desync. Ignoring nil / deferring the deselect used to
                // clear the native blue a frame before the white text reverted -> a white-on-white flash;
                // with our own blue tracking selectedTargets, background and foreground revert together.
                // (The native highlight still draws on top for keyboard focus; both are the system blue.)
                // Only the selected row gets a background; unread is carried by the dot + text alone, not
                // a row wash (matches Apple Mail / another Mac mail app, which mark unread with just the dot).
                // Inset rounded rect, not an edge-to-edge fill: this is the shape macOS draws for a
                // native sidebar selection and the shape Apple Mail uses in its message list, and the
                // sidebar beside this column already shows it. The full-bleed version was a fossil of
                // the GRE-397 race fix, where the simplest thing that stopped a foreground/background
                // desync was a flat Color.
                //
                // The selection is read inside `RowSelectionBackground`'s body (the row's own flag), so the
                // background and the row's onSelection foreground keep one source of truth. Do not
                // pass an isSelected snapshot in: a macOS List recycles rows and will not re-run the
                // builder for unchanged data, so the snapshot goes stale (GRE-380). Not read in THIS
                // closure either (open probe, 2026-12-30): a read here made every row's builder depend
                // on the selection, so each arrow key re-ran them all before the open could start.
                .listRowBackground(RowSelectionBackground(id: row.id, coordinator: coordinator,
                                                          fill: selectionBackground))
        }
        // A fresh table for another list's rows, not an in-place edit of 600 (`MailListModel.listIdentity`).
        .id(coordinator.list.listIdentity)
        // GRE-373's right-click triage, rebuilt for GRE-523: on the LIST, not on each row, so SwiftUI
        // builds it when a menu opens rather than for every row on every list update. AppKit hands it
        // the selection when the click is inside it and the clicked row when it is not, which is the
        // founder's 2026-09-23 rule. Never attach a `.contextMenu` to the row again: see `MailListMenu`.
        .contextMenu(forSelectionType: MailTarget.self) { selection in
            MailListMenu(coordinator: coordinator, targets: coordinator.ordered(selection))
        } primaryAction: { selection in
            // Double-click or Return: a single draft opens in compose (founder, 2026-11-03).
            Task { await coordinator.openPrimaryAction(coordinator.ordered(selection)) }
        }
        // The same system colour as the reading pane beside it, so the two content columns read as one
        // ground. NOT the same as the toolbar any more: GRE-470 moved the band onto `palette.chrome`,
        // one step off this, and the sidebar on the other side is the system material. A List's default
        // background is NOT `windowBackgroundColor`: in dark it draws #1B1B1B against #1E1E1E
        // everywhere else, close enough to miss in light and visible in dark.
        .scrollContentBackground(.hidden)
        .background(Color(nsColor: .windowBackgroundColor))
        // Detects, logs and heals a row that renders collapsed to one line; see `ListLayoutProbe`.
        // A background, so its frame is the List's own, which is how it finds this List's table
        // rather than the sidebar's.
        .background(ListLayoutProbe(rowIDs: coordinator.list.rows.map(\.id)))
        .focused(focusedPane, equals: .list)
        .onChange(of: focusedPane.wrappedValue) { _, pane in rebuildFocus.note(pane) }
        .onChange(of: coordinator.list.listIdentity) { _, _ in
            // Next turn: the new table is not in the window until this update has been applied.
            DispatchQueue.main.async {
                if rebuildFocus.shouldRefocus(current: focusedPane.wrappedValue) { focusedPane.wrappedValue = .list }
            }
        }
        // The case the per-row trigger cannot reach: a filter that leaves too few rows (none, or a few
        // that were on screen already) has no row left to APPEAR, so nothing would ever ask for the
        // next page (`isShortOfRows`, GRE-519: it used to cover only an empty list). This fires again
        // after every page (`mayHaveMore` toggles while one loads), which is why the bound lives in the
        // model's budget and not in `loadMore` (review I1).
        .onChange(of: coordinator.list.wantsAutoPage) { _, stranded in
            guard stranded else { return }
            Task { await coordinator.loadMore() }
        }
        // A real scroll refills the automatic-paging budget; a row merely appearing does not.
        .background(ListScrollObserver { coordinator.listScrolled() })
        // Automatic paging has spent its budget and there is still older mail: say so, and offer to
        // go on. Only reachable when nothing was scrolled, i.e. a filter showing few or no rows.
        //
        // With rows showing, BELOW them in a bottom inset, never over them (GRE-519 item 4): as a
        // bottom overlay it sat on top of the last row. The inset shortens the scrollable area, so the
        // last row can always be scrolled clear of the button. With no rows, centred as before.
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if coordinator.list.pagingStalled, !coordinator.list.rows.isEmpty {
                PagingStalledView(coordinator: coordinator)
                    .frame(maxWidth: .infinity)
                    .background(Color(nsColor: .windowBackgroundColor))
            }
        }
        .overlay(alignment: .center) {
            if coordinator.list.pagingStalled, coordinator.list.rows.isEmpty {
                PagingStalledView(coordinator: coordinator)
            }
        }
        .onChange(of: coordinator.list.rows.count, initial: true) { _, count in
            guard coordinator.shouldTakeListFocus(rowCount: count) else { return }
            // Deferred rather than written inline, and RETRIED. A `FocusState` set during the same
            // update that first presents the view does not reliably take, and a single deferred
            // write can still land before the window is key, where it is dropped silently with
            // nothing to try again: the founder saw focus behave wrongly at launch and correctly a
            // moment later (2026-09-22), which is that shape.
            //
            // It cannot ambush the user, because it stops the moment focus is ANYWHERE. A click on
            // the sidebar during the launch window leaves `focusedPane` naming that pane, which ends
            // the loop rather than being overridden. One second is the ceiling.
            //
            // Inferred, not measured: whether a FocusState write lands is the one thing no test in
            // this package can see.
            Task { @MainActor in
                for _ in 0..<10 {
                    focusedPane.wrappedValue = .list
                    try? await Task.sleep(for: .milliseconds(100))
                    guard focusedPane.wrappedValue == nil else { return }   // it stuck, or the user moved it
                }
            }
        }
    }
}

/// What the list says when automatic paging stops short (review I1): the loaded rows are all it has
/// checked, in the same "loaded" wording as the title (`MailboxTitle`), with one button to go on.
private struct PagingStalledView: View {
    let coordinator: MailboxCoordinator
    var body: some View {
        let unit = coordinator.listMode == .conversations ? "conversations" : "messages"
        VStack(spacing: Space.s2) {
            if coordinator.list.rows.isEmpty {
                Text("No " + [coordinator.list.filter.shortTitle?.lowercased(), unit].compactMap { $0 }
                        .joined(separator: " ") + " loaded")
                    .font(DSFont.sans(FontSize.sm))
                    .foregroundStyle(.secondary)
            }
            Button("Load More") { Task { await coordinator.loadMoreRequested() } }
        }
        .padding(Space.s3)
    }
}

/// GRE-219: the "Categorize" submenu, which moves the row's conversation or message between inbox
/// category tabs. Extracted from the context-menu builder so the nested Menu/ForEach doesn't blow the
/// SwiftUI type-checker's budget. Internal rather than private since GRE-523 moved the menu that uses
/// it into `MailListMenu.swift`.
struct CategorizeMenu: View {
    let coordinator: MailboxCoordinator
    let target: MailTarget
    var body: some View {
        Menu("Categorize") {
            ForEach(MailCategory.allCases, id: \.self) { cat in
                Button(cat.displayName) {
                    Task { await coordinator.recategorize(target, to: cat) }
                }
            }
        }
    }
}

struct MailRowView: View {
    @Environment(\.palette) private var palette
    @Environment(\.appearsActive) private var appearsActive   // GRE-471, see MailListView above
    /// Whose mailbox this is, so the row can show the user's own address as "me" (GRE-475). Nil until
    /// the session resolves it, which reads as the user's own display name until then rather than as
    /// a wrong name.
    @Environment(\.selfAddress) private var selfAddress
    /// Which ground a coloured chip sits on, so its outline can be lifted off it (GRE-407).
    @Environment(\.colorScheme) private var colorScheme
    let row: MailRow
    let coordinator: MailboxCoordinator
    /// Forces the hover state, for render tests only; nil follows the pointer.
    var hoverOverride: Bool? = nil
    @State private var isHovered = false
    private var showsHoverActions: Bool { hoverOverride ?? isHovered }
    // GRE-380: read the selection from the @Observable coordinator INSIDE the row, not as a snapshot
    // passed by the parent. A macOS List recycles rows and won't re-run the builder for a row whose
    // MailRow data is unchanged, so a passed-in isSelected goes stale when selection moves AWAY (the
    // deselected row keeps its onAccent text). Observing here makes every affected row re-render.
    // Through the row's own flag (open probe, 2026-12-30): reading `selectedTargets` re-drew EVERY
    // visible row on each selection change; the flag changes only for the rows that changed. Looked up by
    // `row.id` on every read, so a recycled row reads the flag of the row it now shows.
    private var isSelected: Bool { coordinator.selectionFlag(for: row.id).isSelected }
    // White `onSelection` text applies only while the selection is EMPHASISED (app active), matching
    // MailListView.selectionBackground: when the app is inactive the selection greys, so the row text
    // reverts to its normal colour to stay readable (white on the light unfocused grey is unreadable).
    private var isEmphasized: Bool { isSelected && appearsActive }

    // Unread gets three cues (parity with Apple Mail and other Mac mail apps): a leading accent dot, ink-strength text,
    // and a heavier weight — no row-background wash. Read rows recede to muted text + regular weight
    // with an invisible dot holding the same indent.
    // GRE-380: an EMPHASISED-selected row sits on the saturated system selection blue, so every
    // foreground flips to `onSelection` (white) to stay readable. Do NOT use `onAccent` here: its
    // dark-mode value is near-black (#121317), which is what made dark selection unreadable.
    private var primaryColor: Color {
        isEmphasized ? palette.onSelection.color : (row.isUnread ? palette.text : palette.textMuted).color
    }
    private var mutedColor: Color { isEmphasized ? palette.onSelection.color : palette.textMuted.color }
    private var markColor: Color { isEmphasized ? palette.onSelection.color : palette.accent.color }   // dot / star / count

    var body: some View {
        HStack(alignment: .top, spacing: Space.s2) {
            Circle()
                .fill(row.isUnread ? markColor : Color.clear)
                .frame(width: 7, height: 7)
                .padding(.top, 6)   // roughly center the dot on the sender line
            VStack(alignment: .leading, spacing: Space.s1) {
                HStack {
                    // GRE-475: everyone who has written, then one Draft marker per unsent reply. The
                    // rungs are the founder's degradation ladder and the first that fits wins; the last
                    // is a real rendering, so below the floor the row truncates in the ordinary way.
                    // Four candidates, never a conditional one: an omitted `if` branch is an EmptyView,
                    // which fits any width, so ViewThatFits would render nothing at all.
                    let rungs = participantRungs
                    ViewThatFits(in: .horizontal) {
                        participants(rungs[0])
                        participants(rungs[min(1, rungs.count - 1)])
                        participants(rungs[min(2, rungs.count - 1)])
                        participants(rungs[rungs.count - 1])
                    }
                    if row.messageCount > 1 {
                        Text("\(row.messageCount)")
                            .font(DSFont.sans(FontSize.xs, weight: .medium))
                            .padding(.horizontal, Space.s2)
                            .background(Capsule().fill(isEmphasized ? palette.onSelection.color.opacity(0.22) : palette.accentTint.color))
                            .foregroundStyle(markColor)
                    }
                    Spacer()
                    if let code = row.loginCode {
                        // GRE-571: one click, from the subject or snippet; gone 15 minutes after arrival.
                        // Outside the hover swap, so it shows in both states. Icon only where the label
                        // does not fit, so the narrowest column keeps its star and date.
                        Button { coordinator.copyLoginCode(code) } label: {
                            ViewThatFits(in: .horizontal) {
                                Label("Copy Code", systemImage: "key").labelStyle(.titleAndIcon)
                                Label("Copy Code", systemImage: "key").labelStyle(.iconOnly)
                            }
                            .font(DSFont.sans(FontSize.xs, weight: .medium))
                            .padding(.horizontal, Space.s2)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(isEmphasized ? palette.onSelection.color.opacity(0.22) : palette.accentTint.color))
                            .foregroundStyle(markColor)
                        }
                        .buttonStyle(.plain)
                        .help("Copy the sign-in code")
                        .accessibilityLabel("Copy code \(code)")
                    }
                    StarButton(isStarred: row.isStarred, starredColor: markColor,
                               emptyColor: mutedColor) {
                        await coordinator.toggleStar(row.id)
                    }
                    if showsHoverActions {
                        // GRE-194: the row's own Archive / Trash / Read, in the date's place while hovered.
                        RowHoverActions(row: row, coordinator: coordinator, tint: mutedColor)
                    } else {
                        Text(row.date)
                            .font(DSFont.sans(FontSize.xs, weight: row.isUnread ? .medium : .regular))
                            // Unread date takes the accent (blue), echoing the dot — parity with other Mac mail apps.
                            .foregroundStyle(isEmphasized ? palette.onSelection.color
                                                          : (row.isUnread ? palette.accent.color : palette.textMuted.color))
                            // GRE-450, the list's half of it: the date holds its width and the participant
                            // list is what gives. It was the other way round, which is the defect.
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    accountBadge
                }
                HStack(spacing: Space.s1) {
                    Text(row.subject)
                        .font(DSFont.sans(FontSize.sm, weight: row.isUnread ? .medium : .regular))
                        .foregroundStyle(primaryColor)
                        .lineLimit(1)
                    if row.hasAttachments {
                        // Apple Mail-style attachment indicator: a small paperclip trailing the subject.
                        Spacer(minLength: Space.s2)
                        Image(systemName: "paperclip")
                            .font(DSFont.sans(FontSize.xs))
                            .foregroundStyle(mutedColor)
                            .help("Has attachment")
                    }
                }
                HStack(spacing: Space.s1) {
                    Text(row.snippet)
                        .font(DSFont.sans(FontSize.xs))
                        .foregroundStyle(mutedColor)
                        .lineLimit(1)
                    // GRE-391: membership chips (Inbox / labels), Gmail-style — subtle, inline after the
                    // snippet, and excluding the current mailbox (computed in MailListModel).
                    ForEach(row.chips.indices, id: \.self) { i in chip(row.chips[i]) }
                }
            }
        }
        .padding(.vertical, Space.s1)
        // The whole row, so the actions stay while the pointer crosses the gaps between them.
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
    }

    /// GRE-208, approximating another Mac mail app (founder, 2026-11-25): the account's color and letter after
    /// the date, in All Accounts only. One lookup, no scan (`MailboxCoordinator.rowAccountBadge`). It
    /// keeps its fill on a selected row: the white letter on the fill is what has to read, and it does.
    @ViewBuilder
    private var accountBadge: some View {
        if let badge = coordinator.rowAccountBadge(for: row.id.accountId) {
            Text(badge.letter)
                .font(DSFont.sans(Self.accountBadgeFont, weight: .semibold))
                .foregroundStyle(Color.white)
                .frame(width: Self.accountBadgeSize, height: Self.accountBadgeSize)
                .background(RoundedRectangle(cornerRadius: Self.accountBadgeCorner, style: .continuous)
                    .fill(badge.color.badgeFill.color))
                .fixedSize()
                .padding(.leading, Self.accountBadgeGap)
                .accessibilityHidden(true)
        }
    }

    static let accountBadgeSize: CGFloat = 14
    static let accountBadgeCorner: CGFloat = 3
    static let accountBadgeFont: CGFloat = 10
    /// After the date, on top of the line's own spacing pulled in (see `body`).
    static let accountBadgeGap: CGFloat = 0

    /// The founder's ladder for this row, widest first (GRE-475).
    private var participantRungs: [[Participant]] {
        ParticipantList.ladder(names: ParticipantList.names(row.participants, selfAddress: selfAddress),
                               draftCount: row.draftCount)
    }

    /// One rung as a SINGLE `Text`, built by concatenation rather than an HStack of views.
    ///
    /// That is what lets the whole column truncate as one string once even the floor rung is too wide,
    /// which is the "ordinary truncation" the ladder bottoms out in, while still drawing the Draft
    /// marker differently from a name. An HStack would instead truncate one child and leave the rest.
    ///
    /// Every part carries its own colour explicitly. A colour applied to the concatenation is a default
    /// for parts that set none, and relying on that ordering to keep the marker red is the kind of thing
    /// that silently stops being true.
    private func participants(_ rung: [Participant]) -> some View {
        // Font per part, not one `.font` over the concatenation: an outer font resets a part's weight,
        // so the Draft marker would quietly stop being bolder than the names beside it.
        let base = DSFont.sans(FontSize.sm, weight: .semibold)
        var out = Text("")
        for (i, part) in rung.enumerated() {
            if i > 0 { out = out + Text(", ").font(base).foregroundStyle(primaryColor) }
            switch part {
            case .name(let n): out = out + Text(n).font(base).foregroundStyle(primaryColor)
            case .elision:     out = out + Text("\u{2026}").font(base).foregroundStyle(mutedColor)
            case .draft:
                // Gmail's red, and semibold so the marker still reads as a marker on a selected row,
                // where every foreground flips to white (see `primaryColor`).
                out = out + Text("Draft")
                    .font(DSFont.sans(FontSize.sm, weight: .semibold))
                    .foregroundStyle(isEmphasized ? palette.onSelection.color : palette.danger.color)
            }
        }
        return out.lineLimit(1)
    }

    // Subtle membership chip (GRE-391), Gmail-style: neutral for a mailbox (Inbox); a user label
    // carrying a Gmail colour is drawn as a TINT of the list with ink of the same hue (GRE-407,
    // founder decision 2026-09-23). `LabelColor.chip` holds the rule and the reasoning.
    //
    // No stroke on a coloured chip: the tint is computed to sit a fixed step off the list's own
    // ground, so the shape has an edge by construction. The neutral chips keep theirs.
    @ViewBuilder
    private func chip(_ c: RowChip) -> some View {
        let colours = chipColours(c)
        Text(c.name)
            .font(DSFont.sans(FontSize.xs, weight: .medium))
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(RoundedRectangle(cornerRadius: 4).fill(colours.background))
            .foregroundStyle(colours.foreground)
            .lineLimit(1)
            .fixedSize()
    }

    /// The label's own colour, when it has one and we are not on a selected row.
    ///
    /// A selected row keeps the existing `onSelection` treatment for every chip, so the colour is not
    /// shown there. That is GRE-407's own instruction ("selected-row still overrides chip colors to
    /// onSelection — keep that"), not an oversight: the row is a saturated blue and a tint of the LIST
    /// would have no relationship to it.
    private func chipColours(_ c: RowChip) -> (background: Color, foreground: Color) {
        if isEmphasized {
            return (palette.onSelection.color.opacity(0.22), palette.onSelection.color)
        }
        guard !c.isSystem, let raw = LabelColor.parse(c.colorHex) else {
            return c.isSystem ? (palette.border.color, palette.textMuted.color)
                              : (palette.accentTint.color, palette.accent.color)
        }
        let drawn = LabelColor.chip(raw, on: LabelColor.listGround(dark: colorScheme == .dark))
        return (drawn.fill.color, drawn.text.color)
    }
}

/// The selected row's rounded background (`MailListView.list`). Its own view so the selection is read in
/// its body, not in the List's row builder, where a change re-ran every row's builder on each selection;
/// and through the row's flag, so only the rows whose selection changed re-draw.
private struct RowSelectionBackground: View {
    let id: MailTarget
    let coordinator: MailboxCoordinator
    let fill: Color

    var body: some View {
        if coordinator.selectionFlag(for: id).isSelected {
            RoundedRectangle(cornerRadius: MailboxColumns.selectionCornerRadius, style: .continuous)
                .fill(fill)
                .padding(.horizontal, MailboxColumns.selectionInset)
                .padding(.vertical, 1)
        } else {
            Color.clear
        }
    }
}
