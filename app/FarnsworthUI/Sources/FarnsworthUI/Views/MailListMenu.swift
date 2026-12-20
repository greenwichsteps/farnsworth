import SwiftUI
import AppKit

/// The message list's right-click menu (GRE-523), in another Mac mail app's grouping: state, where the mail
/// lives, organising it, answering it, and links to it.
///
/// **Built once per menu opened, never per row.** It is attached with `.contextMenu(forSelectionType:)`
/// on the List, which SwiftUI evaluates when a menu is asked for. The per-row `.contextMenu` it
/// replaced was evaluated for every row on every list update, which is how an O(n) call inside it made
/// Sent hang for minutes (2026-09-28), and a Label submenu per row would have been rows times labels.
///
/// `targets` is the set AppKit hands the menu, in list order (`MailboxCoordinator.ordered`): the
/// selection when the click lands inside it, and the clicked row alone when it does not, which is the
/// founder's rule from 2026-09-23. Every item acts on exactly these, never on the selection.
///
/// Only actions the app already has elsewhere (founder, 2026-09-28), plus Mark as Important (GRE-524).
/// Open in Separate Window, Filter Messages Like These and Send Again were declined by choice the same
/// day (decision-log 2026-09-28): not missing, not wanted.
struct MailListMenu: View {
    let coordinator: MailboxCoordinator
    let targets: [MailTarget]

    var body: some View {
        // A right-click on the list's empty space hands over no targets, and gets no menu.
        if !targets.isEmpty { items }
    }

    @ViewBuilder private var items: some View {
        let rows = coordinator.rows(for: targets)
        // Captions from the rows the menu will touch (GRE-194's `BulkTriage` rules), and `mailbox` so
        // Move to is withheld in Trash, Spam and Sent exactly as the toolbar withholds it (GRE-392).
        let a = MailboxActionAvailability(target: targets.count == 1 ? targets[0] : nil, rows: rows,
                                          selectionCount: targets.count, newestMessageID: nil,
                                          mailbox: coordinator.selection)
        let one = targets.count == 1 ? targets.first : nil

        // Each direction captured ONCE with its caption (the `SpamAction` rule).
        let read = a.readAction
        Button { Task { await coordinator.markRead(targets, read: read.marksRead) } } label: {
            Label(read.label.title, systemImage: read.label.icon)
        }
        let star = a.starAction
        Button { Task { await coordinator.setStarred(targets, star.starsThem) } } label: {
            Label(star.label.title, systemImage: star.label.icon)
        }
        // Where another Mac mail app puts it, beside the star (GRE-524).
        let important = a.importantAction
        Button { Task { await coordinator.setImportant(targets, important.marksThem) } } label: {
            Label(important.label.title, systemImage: important.label.icon)
        }

        Divider()

        let spam = a.spamAction
        if a.canArchive {
            Button { Task { await coordinator.archive(targets) } } label: {
                Label("Archive", systemImage: "archivebox")
            }
        } else if a.menuOffersMoveToInbox {
            // Not for spam or trash: Not Spam and Put Back below already move the mail out.
            Button { Task { await coordinator.moveToInbox(targets) } } label: {
                Label("Move to Inbox", systemImage: "tray.and.arrow.down")
            }
        }
        Button { Task { await coordinator.perform(spam, on: targets) } } label: {
            Label(spam.label.title, systemImage: spam.label.icon)
        }
        let bin = a.trashAction
        Button { Task { await coordinator.perform(bin, on: targets) } } label: {
            Label(bin.label.title, systemImage: bin.label.icon)
        }

        Divider()

        Menu("Label") { labelItems }
        if a.canMoveTo { Menu("Move to") { moveItems(a) } }
        // Single-row and Inbox-only, which is `canCategorize`'s own doing: Gmail's category tabs are
        // per-message (GRE-444).
        if a.canCategorize, let one { CategorizeMenu(coordinator: coordinator, target: one) }

        // Answering a row is answering one conversation, so these need exactly one target. And never an
        // unsent draft, the `MessageMenuItems` rule: the reply would quote your own unfinished text.
        if let one, !Self.isOnlyDrafts(rows) {
            Divider()
            Button { reply(one) { .reply(parentID: $0, accountId: $1) } } label: {
                Label("Reply", systemImage: "arrowshape.turn.up.left")
            }
            Button { reply(one) { .replyAll(parentID: $0, accountId: $1) } } label: {
                Label("Reply All", systemImage: "arrowshape.turn.up.left.2")
            }
            Button { reply(one) { .forward(parentID: $0, accountId: $1) } } label: {
                Label("Forward", systemImage: "arrowshape.turn.up.right")
            }
            Button { reply(one) { .forwardAsAttachment(parentID: $0, accountId: $1) } } label: {
                Label("Forward as Attachment", systemImage: "paperclip")
            }
        }

        if let one {
            Divider()
            Button("Open in Gmail") {
                Task { if let url = await coordinator.gmailURL(for: one) { NSWorkspace.shared.open(url) } }
            }
            Button("Copy Gmail Link") {
                Task {
                    guard let url = await coordinator.gmailURL(for: one) else { return }
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(url.absoluteString, forType: .string)
                }
            }
            Button("Send Link to…") {
                // The anchor is read NOW, while the event is still the click on this item; after the
                // lookup below it would be whatever event came next.
                guard let anchor = SharePicker.anchorAtPointer() else { return }
                Task {
                    guard let url = await coordinator.gmailURL(for: one) else { return }
                    SharePicker.show(url, at: anchor)
                }
            }
        }
    }

    /// Additive, like the toolbar's Label menu, and refused whole across accounts by `applyLabel`.
    @ViewBuilder private var labelItems: some View {
        let labels = MoveDestinations.applicable(coordinator.sidebar.userLabels, viewing: coordinator.selection)
        if labels.isEmpty {
            Text("No labels")
        } else {
            ForEach(labels) { label in
                Button(label.displayName) { Task { await coordinator.applyLabel(targets, label: label) } }
            }
        }
    }

    /// The same destinations the toolbar and the menu bar list (`MoveDestinations.sections`), and the
    /// same dispatch, over these targets.
    @ViewBuilder private func moveItems(_ a: MailboxActionAvailability) -> some View {
        let labels = MoveDestinations.applicable(coordinator.sidebar.userLabels, viewing: coordinator.selection)
        let d = MoveDestinations.sections(labels: labels, viewing: coordinator.selection,
                                          canMoveToInbox: a.canMoveToInbox, spam: a.spamAction)
        if !d.labels.isEmpty {
            Section("Labels") {
                ForEach(d.labels) { dest in Button(dest.name) { move(dest) } }
            }
        }
        Section("Mailboxes") {
            ForEach(d.mailboxes) { dest in Button(dest.name) { move(dest) } }
        }
    }

    private func move(_ destination: MoveDestination) {
        Task { await MoveDestinations.run(destination, on: targets, coordinator: coordinator) }
    }

    private func reply(_ row: MailTarget,
                       _ intent: @escaping (String, String) -> ComposeModel.Intent) {
        Task { await coordinator.composeReply(to: row, intent) }
    }

    /// A row that is nothing but unsent drafts: a message-mode draft row, or a thread holding only
    /// drafts. A thread with a real message AND a draft reply is not, and answering it is fine.
    static func isOnlyDrafts(_ rows: [MailRow]) -> Bool {
        rows.count == 1 && rows[0].messageCount > 0 && rows[0].draftCount >= rows[0].messageCount
    }
}

/// The macOS share sheet for a link, shared by the per-message menu and the list menu.
///
/// Anchored at the pointer, not at `.zero`. AppKit's content view is unflipped, so a zero rect at its
/// origin is the window's BOTTOM-LEFT corner, and `.minY` prefers to open below that, off the window
/// entirely (whole-branch review, finding 10, on the per-message menu).
enum SharePicker {
    struct Anchor {
        let view: NSView
        let point: NSPoint
    }

    /// Where the current event happened, in the key window's content view. Read synchronously, from
    /// the menu item's action, before anything awaits.
    @MainActor
    static func anchorAtPointer() -> Anchor? {
        guard let view = NSApp.keyWindow?.contentView else { return nil }
        let point = NSApp.currentEvent.map { view.convert($0.locationInWindow, from: nil) } ?? .zero
        return Anchor(view: view, point: point)
    }

    @MainActor
    static func show(_ url: URL, at anchor: Anchor) {
        NSSharingServicePicker(items: [url])
            .show(relativeTo: NSRect(origin: anchor.point, size: .zero), of: anchor.view, preferredEdge: .maxY)
    }
}
