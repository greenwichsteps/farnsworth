import SwiftUI

/// Type-to-jump over every mailbox, label and category — Go > Go to Folder… (⇧⌘O), the item both
/// references carry.
///
/// It exists because the Go menu cannot scale. ⌘1…⌘9 covers the system mailboxes, but a user with
/// twenty labels has no keyboard route to most of their mail, and another Mac mail app solves it the same way.
///
/// The filtering is pure so it can be tested; the sheet around it is placement.
public enum GoToFolder {
    /// A section of results, keeping the sidebar's own grouping.
    public struct Group: Equatable, Identifiable, Sendable {
        public let title: String
        public let items: [SidebarItem]
        public var id: String { title }
    }

    /// Matching items, grouped as the sidebar groups them, with empty sections dropped.
    ///
    /// Grouped rather than flat because the headers carry real information: "Starred" the mailbox and
    /// a user label called "Starred receipts" are different things, and another Mac mail app shows the group for
    /// exactly that reason. Sections keep sidebar order — Mailboxes, Categories, Labels — which is
    /// decreasing familiarity, so an empty query opens on the mailboxes rather than an alphabetised
    /// jumble.
    public static func grouped(_ query: String, in sections: [SidebarModel.Section]) -> [Group] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return sections.compactMap { section in
            // An empty or whitespace-only query matches everything, so opening the sheet shows the
            // full list rather than nothing.
            let hits = trimmed.isEmpty ? section.items : section.items.filter {
                $0.displayName.range(of: trimmed,
                                     options: [.caseInsensitive, .diacriticInsensitive]) != nil
            }
            return hits.isEmpty ? nil : Group(title: section.title, items: hits)
        }
    }

    /// The same results flattened, which is the order the keyboard moves through.
    public static func matches(_ query: String, in sections: [SidebarModel.Section]) -> [SidebarItem] {
        grouped(query, in: sections).flatMap(\.items)
    }

    /// What happens to the highlight when the RESULTS change under it.
    ///
    /// Pure, because it is a rule and not placement, and a rule that lives only in a view modifier is
    /// invisible to the suite. Two behaviours ride on it, both found by review rather than by use:
    ///
    /// - A still-valid selection is KEPT (GRE-440 M4). The results move for reasons other than
    ///   typing: a sidebar reload adds and removes the Outbox row on its own (a send queued or
    ///   drained writes `send_outbox`, which the next sync tick sees as a store change), so
    ///   always resetting to the first item would yank a highlight the user had arrowed to. Keeping
    ///   it also means typing a longer prefix does not throw away a match that still matches.
    /// - But it must be REVEALED again (GRE-445). The selection itself does not change, so nothing
    ///   scroll-on-selection fires, and a highlight that was on screen before the query narrowed can
    ///   sit below the fold with nothing indicating Enter would take it.
    public enum SelectionChange: Equatable, Sendable {
        /// Still in the results: keep it, and scroll it back into view.
        case keepAndReveal(SidebarItem)
        /// Gone from the results: take the first, or nothing if there are none.
        case reset(to: SidebarItem?)
    }

    public static func selection(after items: [SidebarItem],
                                 selected: SidebarItem?) -> SelectionChange {
        if let selected, items.contains(selected) { return .keepAndReveal(selected) }
        return .reset(to: items.first)
    }
}

struct GoToFolderView: View {
    let coordinator: MailboxCoordinator
    @Environment(\.palette) private var palette
    /// The app draws its own selection everywhere (see `MailListView`) and greys it when inactive;
    /// this reproduces that rather than inventing a second selection colour.
    /// `appearsActive`, not the deprecated `controlActiveState` (GRE-471). Both are available at our
    /// macOS 14 floor; the old one is deprecated on 27, and it carried three cases where only the
    /// active/inactive distinction was ever read.
    @Environment(\.appearsActive) private var appearsActive
    @State private var query = ""
    /// The row Enter will take. Nil only when there are no results.
    @State private var selected: SidebarItem?
    @FocusState private var fieldFocused: Bool

    private var groups: [GoToFolder.Group] { GoToFolder.grouped(query, in: coordinator.sidebar.sections) }
    private var flat: [SidebarItem] { groups.flatMap(\.items) }

    private var selectionBackground: Color {
        !appearsActive
            ? Color(nsColor: .unemphasizedSelectedContentBackgroundColor)
            : Color(nsColor: .selectedContentBackgroundColor)
    }

    var body: some View {
        VStack(spacing: 0) {
            field
            Divider()
            if flat.isEmpty {
                Text("No matching folder")
                    .font(DSFont.sans(FontSize.base))
                    .foregroundStyle(palette.textMuted.color)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                results
            }
        }
        .frame(width: 380, height: 340)
        // On the SHEET, not on the text field (GRE-446). They lived on the field, so they only fired
        // while it held focus. GRE-440 made each row a real `Button`, which under Full Keyboard
        // Access turns every row into a Tab stop: once focus left the field, the arrows stopped
        // moving the highlight and Escape stopped working, and since there is deliberately no Cancel
        // button that left a modal with no exit that does not navigate somewhere.
        //
        // Nothing is lost by moving them up. The field still sees ordinary typing; these three keys
        // do not reach a `TextField` as text anyway.
        .onKeyPress(.upArrow) { move(by: -1); return .handled }
        .onKeyPress(.downArrow) { move(by: 1); return .handled }
        .onKeyPress(.escape) { coordinator.dismissFolderPicker(); return .handled }
        .background(palette.surface.color)
        .onAppear {
            fieldFocused = true
            selected = flat.first
        }
        // Keyed on the RESULTS, not on `query`. Typing is not the only thing that moves this list:
        // a sidebar reload adds and removes the Outbox row on its own (a send queued or drained
        // writes `send_outbox`, which the next sync tick sees as a store change), so a
        // selection made with the arrows could point at an item that no longer exists and Enter would
        // navigate to a mailbox that had gone (GRE-440 review, M4). Keeping a still-valid selection
        // rather than always resetting to `first` also means typing a longer prefix does not throw
        // away a highlight that still matches.
        // The rule lives in `GoToFolder.selection(after:selected:)`, which is tested; this is the
        // wiring that applies it.
        .onChange(of: flat) { _, items in
            switch GoToFolder.selection(after: items, selected: selected) {
            case .keepAndReveal(let item): scrollToSelection?(item)
            case .reset(let item): selected = item
            }
        }
    }

    private var field: some View {
        HStack(spacing: Space.s2) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(palette.textMuted.color)
            TextField("Go to folder", text: $query)
                .textFieldStyle(.plain)
                .focused($fieldFocused)
                .onSubmit { if let selected { go(to: selected) } }
            if !query.isEmpty {
                Button { query = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(palette.textMuted.color)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear")
            }
        }
        // ONE font for the whole field, so the glass, the text and the clear button scale together.
        // They were set separately and drifted: the icons had no font at all, so they rendered at the
        // ~13pt default while the text was 20pt — the glass came out SMALLER than the 16pt row icons
        // while its text was LARGER than the row text (founder, 2026-09-11). The field is deliberately
        // larger than the rows, as in both references; what it cannot be is larger in text and smaller
        // in iconography.
        .font(DSFont.sans(FontSize.lg))
        .padding(Space.s4)
    }

    /// Set by `results` once its `ScrollViewReader` exists, so the sheet's `onChange(of: flat)` can
    /// scroll without the proxy having to be lifted out of the view that owns it.
    @State private var scrollToSelection: ((SidebarItem) -> Void)?

    private var results: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(groups) { group in
                        Text(group.title)
                            .font(DSFont.sans(FontSize.sm, weight: .semibold))
                            .foregroundStyle(palette.textMuted.color)
                            .padding(.horizontal, Space.s4)
                            .padding(.top, Space.s3)
                            .padding(.bottom, Space.s1)
                        ForEach(group.items, id: \.self) { item in
                            row(item).id(item)
                        }
                    }
                }
                // The list used to run flush to the sheet's bottom edge (founder, 2026-09-11).
                .padding(.bottom, Space.s3)
            }
            // Keep the highlight visible while the arrows walk past the fold.
            .onChange(of: selected) { _, new in
                if let new { withAnimation(.easeOut(duration: 0.12)) { proxy.scrollTo(new) } }
            }
            .onAppear {
                scrollToSelection = { item in
                    withAnimation(.easeOut(duration: 0.12)) { proxy.scrollTo(item) }
                }
            }
        }
    }

    /// A real `Button`, not a `Label` with `onTapGesture`. The tap gesture worked for a mouse but
    /// carried no button trait, so VoiceOver did not announce these as activatable and there was no
    /// route to them except Return on the field.
    private func row(_ item: SidebarItem) -> some View {
        let isSelected = selected == item
        // A click behaves exactly like Enter on that row.
        return Button { go(to: item) } label: {
            Label(item.displayName, systemImage: item.icon)
                .font(DSFont.sans(FontSize.base))
                .foregroundStyle(isSelected ? palette.onSelection.color : palette.text.color)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, Space.s3)
                .padding(.vertical, Space.s2)
                .background(
                    RoundedRectangle(cornerRadius: Radius.sm)
                        .fill(isSelected ? selectionBackground : .clear)
                )
                .padding(.horizontal, Space.s2)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        // The highlight is drawn with a background fill, which VoiceOver cannot see. Without this
        // there is no way to hear which row Enter would take (GRE-446).
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
        // Hovering moves the pending selection, so the mouse and the keyboard cannot disagree
        // about what Enter would do.
        .onHover { if $0 { selected = item } }
    }

    /// Moves the highlight through the FLATTENED results, so it crosses section headers rather than
    /// stopping at them. Clamped rather than wrapping: wrapping from Trash back to Inbox on one extra
    /// keypress is disorienting in a list you are reading.
    private func move(by delta: Int) {
        guard !flat.isEmpty else { return }
        let current = selected.flatMap { flat.firstIndex(of: $0) } ?? 0
        selected = flat[min(max(current + delta, 0), flat.count - 1)]
    }

    private func go(to item: SidebarItem) {
        coordinator.dismissFolderPicker()
        coordinator.requestListFocus()   // see `requestListFocus`: the arrows follow the jump
        Task { await coordinator.select(item: item) }
    }
}
