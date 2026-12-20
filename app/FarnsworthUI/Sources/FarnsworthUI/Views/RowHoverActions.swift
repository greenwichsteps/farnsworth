import SwiftUI

/// Archive, Trash and Read/Unread on a list row while the pointer is over it, in place of the date
/// (GRE-194, founder option (a), 2026-11-02: another Mac mail app's shape; the row's star stays where it is).
///
/// Acts on the HOVERED row, never the selection, and asks the same `MailboxActionAvailability` the
/// toolbar and the list's menu ask, built from this row alone: no scan of the list per row (the 2026-09-28
/// hang). Each direction is captured once with its caption (the `SpamAction` rule).
struct RowHoverActions: View {
    enum Kind: Equatable { case archive, trash(TrashAction), read(ReadAction) }

    let row: MailRow
    let coordinator: MailboxCoordinator
    let tint: Color

    /// What a row offers, in order, in the mailbox on screen. Pure, for the test.
    static func offered(row: MailRow, mailbox: SidebarItem?) -> [Kind] {
        let a = MailboxActionAvailability(target: row.id, row: row, newestMessageID: nil, mailbox: mailbox)
        return (a.canArchive ? [.archive] : []) + [.trash(a.trashAction), .read(a.readAction)]
    }

    /// The one write each button makes, on this row's target alone.
    @MainActor
    static func perform(_ kind: Kind, on target: MailTarget, coordinator: MailboxCoordinator) async {
        switch kind {
        case .archive: await coordinator.archive([target])
        case .trash(let bin): await coordinator.perform(bin, on: [target])
        case .read(let read): await coordinator.markRead([target], read: read.marksRead)
        }
    }

    static func label(_ kind: Kind) -> ActionLabel {
        switch kind {
        case .archive: ActionLabel(title: "Archive", icon: "archivebox")
        case .trash(let bin): bin.label
        case .read(let read): read.label
        }
    }

    var body: some View {
        HStack(spacing: Space.s2) {
            ForEach(Array(Self.offered(row: row, mailbox: coordinator.selection).enumerated()), id: \.offset) { _, kind in
                let label = Self.label(kind)
                Button { Task { await Self.perform(kind, on: row.id, coordinator: coordinator) } } label: {
                    Image(systemName: label.icon)
                        .font(DSFont.sans(FontSize.xs))
                        .foregroundStyle(tint)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(label.title)
                .accessibilityLabel(label.title)
            }
        }
        .fixedSize()
    }
}

/// Swiping a list row (founder, 2026-11-24): left archives, right marks read or unread, as in Apple
/// Mail. Trash and star stay on hover. The same `Kind`s, availability rules and writes as the hover
/// buttons, so a swipe and a click can never disagree about what a row offers.
enum RowSwipeActions {
    /// Archive, or nothing where Archive means nothing: no other action is put under the same gesture,
    /// so a full swipe in Trash can never become Delete Forever.
    static func left(row: MailRow, mailbox: SidebarItem?) -> RowHoverActions.Kind? {
        RowHoverActions.offered(row: row, mailbox: mailbox).first { $0 == .archive }
    }

    /// Mark read, or unread, whichever the row is not.
    static func right(row: MailRow, mailbox: SidebarItem?) -> RowHoverActions.Kind? {
        RowHoverActions.offered(row: row, mailbox: mailbox).first {
            if case .read = $0 { return true }
            return false
        }
    }
}
