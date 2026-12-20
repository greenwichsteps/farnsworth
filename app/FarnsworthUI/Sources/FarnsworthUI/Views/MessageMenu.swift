import AppKit
import SwiftUI

/// What the per-message menu can do (GRE-476 item 2), bundled so `MessageView` and
/// `CollapsedMessageRow` take one parameter instead of nine.
///
/// Only the actions that need the coordinator or the seam are here. Copying and opening a link are
/// local to the pasteboard and `NSWorkspace`, so they live in the menu itself rather than being
/// threaded through two views as closures that every caller would have to spell identically.
struct MessageMenuActions {
    let onReply: () -> Void
    let onReplyAll: () -> Void
    let onForward: () -> Void
    /// The original as a `.eml` rather than quoted into the body: the message itself,
    /// headers and all, for handing to someone who needs to inspect it.
    let onForwardAsAttachment: () -> Void
    let onToggleRead: () -> Void
    let onTrashMessage: () -> Void
    let onViewRawSource: () -> Void
    /// Print or export THIS message (founder, 2026-09-23). Per-message, because this is a per-message
    /// menu; ⌘P and File > Export as PDF still take the whole conversation, so both scopes are
    /// reachable without either one duplicating the other.
    let onPrint: () -> Void
    let onExportPDF: () -> Void
    /// The read toggle's CAPTION, captured with the action it dispatches rather than recomputed from
    /// the message when the menu draws. `ReadingMessage.isUnread` is a snapshot, and the whole-branch
    /// review found the two diverging on the commonest path of all: `loadOpened` renders the pane and
    /// then marks the conversation read, so the menu said "Mark as Read" and marked it UNREAD.
    /// `isUnread` is refreshed at source now, and this makes the caption and the action one decision
    /// anyway, which is the `SpamAction` rule this project already mandates.
    let readAction: ActionLabel
    /// Trash or Put Back, likewise carried rather than recomputed. Hardcoding "Trash Message" beside a
    /// closure that computed the direction gave the Trash mailbox a red destructive entry that
    /// RESTORED mail (review finding 2).
    let trashAction: TrashAction
    /// Nil on anything that is not a draft: its trash is a different operation from an ordinary
    /// message's, and Put Back is its inverse (GRE-476 item 1, GRE-481).
    let onTrashDraft: (() -> Void)?
    /// Block or Unblock the sender (GRE-577), captured with its caption by the coordinator; nil where
    /// blocking makes no sense (a draft, your own mail, an address the allowlist refuses).
    var blockAction: BlockSenderAction? = nil
    var onBlock: (BlockSenderAction) -> Void = { _ in }
    /// GRE-574: ask to unsubscribe from this message's list. Nil when the message offers no
    /// Unsubscribe (no usable header, Spam, your own mail), which keeps the menu item AND the bar off
    /// it: neither can be a dead control. A `var` defaulted to nil so `.none` and previews draw neither.
    var onUnsubscribe: (() -> Void)? = nil
    /// Unsubscribed already this session: the bar says so and the menu item goes.
    var isUnsubscribed = false
    /// The mailing-list bar's ×, and whether it was used: the bar goes for the session, the menu item stays.
    var onCloseUnsubscribeBar: (() -> Void)? = nil
    var isUnsubscribeBarClosed = false

    /// Every action a no-op, for tests and previews that render a row without driving it.
    ///
    /// A computed property, not a `static let`: the closures are `@MainActor`-bound view callbacks,
    /// so a shared instance would be global mutable state under Swift 6 strict concurrency.
    static var none: MessageMenuActions {
        MessageMenuActions(onReply: {}, onReplyAll: {}, onForward: {}, onForwardAsAttachment: {},
                           onToggleRead: {},
                           onTrashMessage: {}, onViewRawSource: {},
                           onPrint: {}, onExportPDF: {},
                           readAction: .readToggle(isUnread: false), trashAction: .trash,
                           onTrashDraft: nil)
    }
}

/// The menu body itself, shared by the right-click menu and the header's ellipsis so the two cannot
/// drift. Another Mac mail app's set, minus what this app cannot honestly build yet (founder decision,
/// 2026-09-21): Export as PDF, Print, Forward as Attachment and Send Again are their own slices, and
/// Open in Separate Window and Copy Link are blocked on architecture we do not have (the app is
/// deliberately single-window, and a deep link needs a registered URL scheme). No star entry, because
/// another Mac mail app has none either: the star lives on the message row.
struct MessageMenuItems: View {
    let message: ReadingMessage
    let actions: MessageMenuActions

    var body: some View {
        // Replying to an unsent draft, or marking one unread, are both nonsense: the reply would be
        // addressed to yourself quoting your own unfinished text, and the read toggle would put an
        // unread count on the Drafts mailbox (review finding 6). A draft keeps the entries that do
        // mean something: its own trash, the links, the id and the source.
        if !message.isDraft {
            Button("Reply", action: actions.onReply)
            Button("Reply All", action: actions.onReplyAll)
            Button("Forward", action: actions.onForward)
            Button("Forward as Attachment", action: actions.onForwardAsAttachment)
            Divider()
            Button(actions.readAction.title, action: actions.onToggleRead)
        }
        if let onTrashDraft {
            // A draft's trash is `messages.trash` on the draft, and Put Back is its inverse. An
            // ordinary Trash Message entry beside it would be a second name for the same action.
            Button(DraftTrashButton.caption(actions.trashAction),
                   role: actions.trashAction == .trash ? .destructive : nil, action: onTrashDraft)
        } else {
            // Caption AND role from the carried direction: in the Trash this reads "Move Back" and is
            // not destructive, because there it restores.
            Button(actions.trashAction == .trash ? "Trash Message" : TrashAction.putBack.label.title,
                   role: actions.trashAction == .trash ? .destructive : nil,
                   action: actions.onTrashMessage)
        }
        if let block = actions.blockAction {
            Button(block.title) { actions.onBlock(block) }
        }
        if let onUnsubscribe = actions.onUnsubscribe, !actions.isUnsubscribed {
            // The ellipsis because it opens a confirmation (GRE-574).
            Button("Unsubscribe…", action: onUnsubscribe)
        }
        Divider()
        Button("Print…", systemImage: "printer", action: actions.onPrint)
        Button("Export as PDF…", systemImage: "arrow.down.document", action: actions.onExportPDF)
        Divider()
        if let url = GmailLink.url(messageID: message.id) {
            Button("Open in Gmail") { NSWorkspace.shared.open(url) }
            Button("Copy Gmail Link") { copy(url.absoluteString) }
            // The macOS share sheet. Anchored on
            // the key window because a menu item has no view to anchor a picker to by the time it runs.
            Button("Send Link to…") { share(url) }
        }
        Divider()
        // Gmail's own id for the message, which is what a bug report or an API call needs. NOT the
        // RFC 5322 Message-ID: the sync does not store that header.
        Button("Copy Server ID") { copy(message.id) }
        Button("View Raw Source", action: actions.onViewRawSource)
    }

    private var onTrashDraft: (() -> Void)? { actions.onTrashDraft }

    private func copy(_ s: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(s, forType: .string)
    }

    /// At the pointer; see `SharePicker` for why that is not `.zero`.
    private func share(_ url: URL) {
        guard let anchor = SharePicker.anchorAtPointer() else { return }
        SharePicker.show(url, at: anchor)
    }
}

/// Attaches the menu as a right-click menu.
///
/// **Attach this to a header or a collapsed row, never to a view containing the message body.**
/// SwiftUI attaches the gesture to whatever it wraps, and on an open message the body is a
/// `WKWebView`: wrapping it would take the right-click away from WebKit's own Copy menu, so selecting
/// text in a newsletter and right-clicking would stop offering to copy it. That is the same hazard
/// GRE-476 item 1 recorded when it attached a draft-only menu.
struct MessageContextMenu: ViewModifier {
    let message: ReadingMessage
    let actions: MessageMenuActions

    func body(content: Content) -> some View {
        content.contextMenu { MessageMenuItems(message: message, actions: actions) }
    }
}
