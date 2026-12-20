import SwiftUI

/// The toolbar's "Move to" control (GRE-388, GRE-390, GRE-392).
///
/// A POPOVER rather than a `Menu`, and that is forced rather than preferred: the founder's mockup puts
/// a filter field at the top of this list, and an `NSMenu` has nowhere to host a text field. The menu
/// bar's copy stays a `Menu` for the same reason in reverse, so the two surfaces differ in
/// presentation. They do not differ in CONTENT: both read `MoveDestinations`, and both route an entry
/// through `MoveDestinations.run`. They used to differ in both, and nothing noticed.
struct MoveToButton: View {
    @Environment(\.palette) private var palette
    let coordinator: MailboxCoordinator
    @State private var isPresented = false
    @State private var query = ""
    @FocusState private var filterFocused: Bool

    var body: some View {
        Button { isPresented = true } label: { Label("Move to", systemImage: "folder") }
            .help("Move to")
            .popover(isPresented: $isPresented, arrowEdge: .bottom) { content }
            // The filter field takes key input, and ⌘⌫ is also Cocoa's `deleteToBeginningOfLine`, so
            // clearing a line of the query would otherwise trash the thread behind the popover. That
            // is GRE-440's defect exactly, and the reason `isModalPresented` is a hand-maintained
            // list: every new thing that takes the keyboard has to join it.
            .onChange(of: isPresented) { _, up in
                up ? coordinator.viewDidPresentModal() : coordinator.viewDidDismissModal()
            }
            // ⇧⌘M and the Gmail preset's `v` (GRE-404). The menu and the router can only ask; this view
            // owns the popover. Only reachable where this button exists (`canMoveTo`).
            .onChange(of: coordinator.moveToRequests) { isPresented = true }
    }

    private var all: (labels: [MoveDestination], mailboxes: [MoveDestination]) {
        let a = MailboxActionAvailability(coordinator)
        return MoveDestinations.sections(labels: coordinator.sidebar.userLabels,
                                         viewing: coordinator.selection,
                                         canMoveToInbox: a.canMoveToInbox, spam: a.spamAction)
    }

    private var content: some View {
        let all = all
        return MoveToList(all: all,
                          labels: MoveDestinations.matching(all.labels, query: query),
                          mailboxes: MoveDestinations.matching(all.mailboxes, query: query),
                          query: $query, filterFocused: $filterFocused) { destination in
            isPresented = false
            Task { await MoveDestinations.run(destination, onSelectionOf: coordinator) }
        }
    }
}

/// The popover's contents: the filter field and the sectioned list.
///
/// Separate from the button so it can be RENDERED and looked at without a running app, which is how
/// the GRE-475 degradation ladder was checked. A view that only exists inside a popover cannot be
/// seen any other way: the app offers no way to click one open from here.
struct MoveToList: View {
    @Environment(\.palette) private var palette
    /// Every destination, filtered or not. It is drawn HIDDEN behind the visible list purely to fix
    /// the box's height (founder-reported, 2026-09-21): an `NSPopover` sizes to its content when it is
    /// presented and will SHRINK as that content shrinks, but it does not grow back, so filtering down
    /// to "No matches" and then clearing the field left a box too small for the list it was showing.
    ///
    /// Reserving the full height also fixes the smaller annoyance underneath that one, which is that
    /// the box would jump on every keystroke. What you can move to does not change as you type; only
    /// what is currently visible does.
    let all: (labels: [MoveDestination], mailboxes: [MoveDestination])
    let labels: [MoveDestination]
    let mailboxes: [MoveDestination]
    @Binding var query: String
    var filterFocused: FocusState<Bool>.Binding
    let onPick: (MoveDestination) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            TextField("Filter", text: $query)
                .textFieldStyle(.roundedBorder)
                .focused(filterFocused)
                .padding(Space.s2)
                // Focused on open so the field can be typed into immediately, which is the whole
                // point of it. `.task` rather than `.onAppear`: the field is not in the responder
                // chain for the first frame of a popover's presentation animation.
                .task { filterFocused.wrappedValue = true }
            Divider()
            ScrollView {
                ZStack(alignment: .topLeading) {
                    // Layout only. `.hidden()` still participates in layout, which is the whole point.
                    VStack(alignment: .leading, spacing: 0) {
                        section("Labels", all.labels)
                        section("Mailboxes", all.mailboxes)
                    }
                    .hidden()
                    .accessibilityHidden(true)

                    if labels.isEmpty && mailboxes.isEmpty {
                        Text("No matches")
                            .font(DSFont.sans(FontSize.sm))
                            .foregroundStyle(palette.textMuted.color)
                            .padding(.horizontal, Space.s3)
                            .padding(.top, Space.s2)
                    } else {
                        VStack(alignment: .leading, spacing: 0) {
                            section("Labels", labels)
                            section("Mailboxes", mailboxes)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .topLeading)
                .padding(.vertical, Space.s1)
            }
            .frame(maxHeight: 280)
        }
        .frame(width: 240)
    }

    @ViewBuilder
    private func section(_ title: String, _ items: [MoveDestination]) -> some View {
        if !items.isEmpty {
            Text(title)
                .font(DSFont.sans(FontSize.xs, weight: .medium))
                .foregroundStyle(palette.textMuted.color)
                .padding(.horizontal, Space.s3)
                .padding(.top, Space.s2)
                .padding(.bottom, 2)
            ForEach(items) { destination in
                MoveToRow(destination: destination) { onPick(destination) }
            }
        }
    }
}

/// One destination. Its own view so the hover highlight has somewhere to keep state.
struct MoveToRow: View {
    @Environment(\.palette) private var palette
    let destination: MoveDestination
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: Space.s2) {
                Image(systemName: destination.icon)
                    .frame(width: 16)
                    .foregroundStyle(hovering ? palette.onSelection.color : palette.textMuted.color)
                Text(destination.name)
                    .foregroundStyle(hovering ? palette.onSelection.color : palette.text.color)
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .font(DSFont.sans(FontSize.sm))
            .padding(.horizontal, Space.s2)
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity, alignment: .leading)
            // The same selection blue the message list and the address tokens use, so the app has one
            // highlight rather than three that nearly match (the GRE-480 finding).
            .background(RoundedRectangle(cornerRadius: Radius.sm)
                .fill(hovering ? Color(nsColor: .selectedContentBackgroundColor) : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.horizontal, Space.s2)
        .onHover { hovering = $0 }
    }
}
