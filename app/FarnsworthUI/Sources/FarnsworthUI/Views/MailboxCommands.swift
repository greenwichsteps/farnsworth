import SwiftUI
import MailStore

/// The mailbox window's menu bar (GRE-440), and the single home for every keyboard accelerator.
///
/// ## Why the menu bar owns the keyboard
///
/// This app has shipped the same defect twice: an accelerator whose button is not in the responder
/// chain silently never fires. ⇧⌘J was dead for a release inside a closed inline `Menu` (GRE-183), and
/// GRE-432 then put seven accelerators on toolbar items, which macOS can collapse into the overflow
/// chevron. The stopgap was a view of hidden zero-frame, opacity-0 buttons whose only job was to stay
/// in the chain. **That file is deleted by this one.** Menu items are always in the responder chain,
/// and they are discoverable: the user sees the key next to the action.
///
/// Each shortcut is declared EXACTLY ONCE, here. Two claimants for one key equivalent leaves one of
/// them silently dead, which is the whole defect class this is meant to close.
///
/// ### One thing NOT to re-fix, because it was tested
///
/// GRE-440's review argued that `.disabled(…)` on a command item is a snapshot refreshed only when
/// AppKit sends the menu `menuNeedsUpdate`, i.e. when the user opens that menu — which would leave
/// every accelerator here frozen dead on a fresh launch, since the tree is first built during
/// sign-in check when `mailbox` is nil. It was measured in probe apps driven by synthesized
/// `NSEvent`s, where a gated item did stay dead.
///
/// **It did not reproduce in this app under real key presses**, in either direction. Two founder
/// tests, 2026-09-11, neither with the menu ever opened. Disabled to enabled: fresh launch, click a
/// thread, ⌘R, and Reply opened. Enabled to disabled: with compose up, ⌘⌫ cleared a line of text
/// rather than reaching Move to Trash, which `isBlocked` had just disabled. That is an OBSERVATION,
/// not an established mechanism — what it rules out is the frozen-snapshot behaviour the
/// synthesized-event probe showed. Do not add a hidden-button backstop on the strength of that probe:
/// it would put two claimants on every key, which is the defect above.
///
/// ## Layout
///
/// It follows the menus Mac mail apps share, Apple Mail's above all. Two structural choices:
///
///  - **`Go`, not Mail's `Mailbox`.** Mail's Mailbox menu is mailbox *management* — New Mailbox,
///    Rebuild, Erase Deleted Items — which is IMAP-shaped and largely meaningless for a Gmail-only
///    client. So navigation is in `Go` and account sync in the app menu, and `SidebarItem` already enumerates exactly what belongs in `Go`.
///  - **Sync lives in the APP menu**, as Synchronize Accounts, because it is app-wide
///    rather than message-scoped. That also gives ⇧⌘N a discoverable home: the GRE-432 review found it
///    had none after the refresh button was cut, and `isSyncing` had no UI consumer at all.
///
/// Deliberately NOT here: Snooze. Gmail's API exposes no snooze endpoint (`SNOOZED` is not
/// API-settable — verified on the live account), so it would be a native feature needing a
/// scheduler. A stub menu item would promise something the data model cannot do.

// MARK: - Reaching the mailbox from the menu bar

/// `Commands` are declared on the `App`, outside any window's view tree, so they cannot reach the
/// coordinator through the environment. The focused value is the sanctioned channel — and because it
/// is nil whenever no mailbox window has focus, every item below disables itself for free during
/// onboarding, syncing and the failure card.
public struct MailboxFocusedValueKey: FocusedValueKey {
    public typealias Value = MailboxCoordinator
}

extension FocusedValues {
    public var mailbox: MailboxCoordinator? {
        get { self[MailboxFocusedValueKey.self] }
        set { self[MailboxFocusedValueKey.self] = newValue }
    }
}

// MARK: - The commands

public struct MailboxMenuCommands: Commands {
    @FocusedValue(\.mailbox) private var mailbox

    public init() {}

    /// The shared rules, so this menu offers exactly what `MailboxToolbar` offers. See
    /// `MailboxActionAvailability` for why that is not maintained by eye any more.
    private var actions: MailboxActionAvailability { .init(mailbox) }
    private var labels: [UserLabel] {
        MoveDestinations.applicable(mailbox?.sidebar.userLabels ?? [], viewing: mailbox?.selection)
    }

    /// Nothing that touches mail or moves navigation may be reachable while a sheet owns the window.
    /// See `MailboxCoordinator.isModalPresented` — ⌘⌫ over the compose sheet was trashing the thread
    /// behind it.
    private var isBlocked: Bool { mailbox == nil || mailbox?.isModalPresented == true }

    public var body: some Commands {
        // Built ONCE per body: `actions` is a computed property that reads the selection's rows, and every
        // read used to rebuild it (perf P7). This local shadows the property for the whole body.
        let actions = self.actions
        // Replaces the default New Window item rather than sitting beside it. `WindowGroup` binds
        // ⌘N to New Window, which was ambiguous with our New Message all along (GRE-432 review, M4).
        // Another Mac mail app's File menu has no New Window either — it is a single-main-window app, as we are.
        CommandGroup(replacing: .newItem) {
            // From the viewed account (GRE-512), exactly as the toolbar button.
            Button("New Message", systemImage: "square.and.pencil") {
                if let mailbox, let account = mailbox.newMessageDefaultAccount {
                    mailbox.compose(.new(to: "", accountId: account))
                }
            }
                .keyboardShortcut("n", modifiers: .command)
                // Blocked while composing: a second intent would swap the presented sheet's content.
                // Also with no account at all, since a message has nowhere to send from.
                .disabled(isBlocked || mailbox?.newMessageDefaultAccount == nil)
        }

        // File > Print (GRE-189). `CommandGroup(replacing: .printItem)` rather than a Button beside
        // it: SwiftUI supplies a disabled "Print…" in File already, and two items with ⌘P is the
        // two-claimants-for-one-key shape that made ⇧⌘J dead once before (GRE-183).
        CommandGroup(replacing: .printItem) {
            // Export sits beside Print because it IS printing: the same document, the same locked-down
            // view, told to save rather than to open a panel (GRE-442).
            Button("Export as PDF…", systemImage: "arrow.down.document") { exportConversation() }
                .disabled(!canPrint)
            Button("Print…", systemImage: "printer") { printConversation() }
                .keyboardShortcut("p", modifiers: .command)
                .disabled(!canPrint)
        }

        CommandGroup(after: .appInfo) {
            Divider()
            Button("Synchronize Accounts", systemImage: "arrow.clockwise") {
                // The explicit "catch up with Gmail", so it lists labels too (GRE-485).
                if let mailbox { Task { await mailbox.syncNow(reconcilingLabels: true) } }
            }
            .keyboardShortcut("n", modifiers: [.shift, .command])
            // Guarded exactly as the cut toolbar button was, so holding the key cannot stack deltas.
            // Deliberately NOT blocked during compose: a background delta disrupts nothing on screen.
            .disabled(mailbox == nil || mailbox?.isSyncing == true)
        }

        // Mailbox-wide search, distinct from in-text Find — the split both references make. Ours had
        // no menu path at all, so the toolbar field was the only way in.
        CommandGroup(after: .textEditing) {
            Divider()
            Button("Search Mail", systemImage: "magnifyingglass") { mailbox?.requestSearchFocus() }
                .keyboardShortcut("f", modifiers: .command)
                // Blocked while a sheet is up: the field it focuses is behind that sheet.
                .disabled(isBlocked)
        }

        CommandGroup(after: .toolbar) {
            // Disabled with threading off (GRE-448 §7.5): a single message has nothing to expand.
            Button("Expand All Conversations") { mailbox?.reading.setAllExpanded(true) }
                .disabled(!(mailbox?.canExpandAllConversations ?? false))
            Button("Collapse All Conversations") { mailbox?.reading.setAllExpanded(false) }
                .disabled(!(mailbox?.canExpandAllConversations ?? false))
            Divider()
            // The same viewer the per-message menu opens (GRE-476), on the NEWEST message in the pane
            // — the GRE-197 rule every message-scoped command here follows, since the menu bar has no
            // message under a cursor to mean instead.
            Button("Raw Source") {
                // Both the id and its account (same GRE-205 shape as `reply(_:)` below): a message
                // with no known account is refused rather than guessed at `Account.migratedID`.
                // Read at click time (`self.actions`), not the render-time local the `.disabled` below uses.
                let now = self.actions
                if let mailbox, let id = now.newestMessageID, let accountId = now.newestMessageAccountId {
                    mailbox.requestRawSource(messageID: id, accountId: accountId)
                }
            }
            .keyboardShortcut("u", modifiers: [.option, .command])
            .disabled(isBlocked || actions.newestMessageID == nil || actions.newestMessageAccountId == nil)
        }

        CommandMenu("Go") { goItems }
        CommandMenu("Message") { messageItems }

        // GRE-404. Not mailbox-gated: the list of keys is worth reading with no mailbox open.
        // GRE-580: Help > Send Feedback…, also not mailbox-gated (a tester may be stuck before sign-in).
        CommandGroup(after: .help) {
            SendFeedbackMenuItem()
            KeyboardShortcutsMenuItem()
        }
    }

    // MARK: Go

    /// Built from the live sidebar, so user labels and inbox categories appear without being listed
    /// here, and a mailbox that did not sync does not show up at all.
    @ViewBuilder private var goItems: some View {
        // Below the numbered mailboxes, as both references place it: ⌘1…⌘9 cannot scale past nine, and
        // a user with twenty labels otherwise has no keyboard route to most of their mail.
        Button("Go to Folder…", systemImage: "folder") { mailbox?.requestGoToFolder() }
            .keyboardShortcut("o", modifiers: [.shift, .command])
            .disabled(isBlocked)

        Divider()

        // The accounts, as the sidebar's picker lists them, which scrolls away with the list (2026-12-04).
        if let mailbox, ScopePicker.isDrawn(known: mailbox.knownAccounts) {
            Section("Accounts") {
                ForEach(ScopePicker.goMenuEntries(known: mailbox.knownAccounts, pause: mailbox.focusPause),
                        id: \.self) { accountItem($0, in: mailbox) }
            }
        }

        if let mailbox {
            ForEach(mailbox.sidebar.sections) { section in
                Section(section.title) {
                    // Digits go to the system mailboxes only, and `GoMenuNumbering` is what keeps a
                    // transient Outbox row from renumbering the ones behind it.
                    if section.id == "system" {
                        ForEach(GoMenuNumbering.number(section.items)) { entry in
                            goButton(entry.item, digit: entry.digit)
                        }
                    } else {
                        ForEach(section.items, id: \.self) { goButton($0, digit: nil) }
                    }
                }
            }
        }
    }

    /// A mailbox in the Go menu.
    ///
    /// `.labelStyle(.titleAndIcon)` is not decoration (GRE-471). macOS 27 "presents a reduced set of
    /// menu item images" and by default "hides all menu item symbol images" (WWDC26 release notes), so
    /// without it every mailbox in this menu loses the icon that distinguishes Inbox from Sent from
    /// Spam at a glance. The icons are the whole reason `SidebarItem` owns an `icon`.
    @ViewBuilder private func goButton(_ item: SidebarItem, digit: Int?) -> some View {
        let go = Button(item.displayName, systemImage: item.icon) {
            guard let mailbox else { return }
            mailbox.requestListFocus()   // you jumped here to read this mailbox's mail (GRE-472)
            Task { await mailbox.select(item: item) }
        }
        .labelStyle(.titleAndIcon)
        .disabled(isBlocked)
        if let digit {
            go.keyboardShortcut(KeyEquivalent(Character("\(digit)")), modifiers: .command)
        } else {
            go
        }
    }

    /// One account in Go, checked while it is the scope; ⌃⌘ and its digit, when it has one.
    @ViewBuilder private func accountItem(_ entry: ScopePicker.GoMenuEntry, in mailbox: MailboxCoordinator) -> some View {
        let item = Toggle(entry.title, isOn: Binding(
            get: { mailbox.scope == entry.scope },
            set: { _ in Task { await mailbox.setScope(entry.scope) } }))
            .disabled(isBlocked)
        if let digit = entry.digit {
            item.keyboardShortcut(KeyEquivalent(Character("\(digit)")), modifiers: [.control, .command])
        } else {
            item
        }
    }

    // MARK: Message

    @ViewBuilder private var messageItems: some View {
        let a = actions
        let canTriage = !isBlocked && a.canTriage
        let canReply = !isBlocked && a.canReply

        // Apple Mail's Message > Send (founder, 2026-11-10), for the compose window in front. ⌘Return
        // as in another Mac mail app and Apple Mail's own; ⇧⌘D also sends, from the compose window itself.
        Button("Send", systemImage: "paperplane") { FrontCompose.shared.send?() }
            .keyboardShortcut(.return, modifiers: .command)
            // `ComposeModel.canSend` through `FrontCompose` (GRE-293): off while the message is over
            // Gmail's size limit, by the same predicate as the window's own Send button.
            .disabled(!FrontCompose.shared.canSend)
        Divider()

        Button("Reply", systemImage: "arrowshape.turn.up.left") { reply { .reply(parentID: $0, accountId: $1) } }
            .keyboardShortcut("r", modifiers: .command)
            .disabled(!canReply)
        Button("Reply All", systemImage: "arrowshape.turn.up.left.2") { reply { .replyAll(parentID: $0, accountId: $1) } }
            .keyboardShortcut("r", modifiers: [.shift, .command])
            .disabled(!canReply)
        Button("Forward", systemImage: "arrowshape.turn.up.right") { reply { .forward(parentID: $0, accountId: $1) } }
            .keyboardShortcut("f", modifiers: [.shift, .command])
            .disabled(!canReply)
        // No accelerator. Apple Mail gives this one none either, and every key in this menu is
        // declared exactly once on purpose: a second claimant makes one of them silently dead.
        Button("Forward as Attachment", systemImage: "paperclip") { reply { .forwardAsAttachment(parentID: $0, accountId: $1) } }
            .disabled(!canReply)

        Divider()

        // PAIRS, captured once, like the bin and spam ones below: the caption and the write come from
        // the same value, so they cannot disagree however stale the menu is. Over a multi-selection
        // the direction is `BulkTriage`'s, and the write is ABSOLUTE rather than per-row.
        let read = a.readAction
        Button(read.label.title, systemImage: read.label.icon) {
            actOnSelection { await $0.perform(read) }
        }
        .keyboardShortcut("u", modifiers: [.shift, .command])
        .disabled(!canTriage)
        let star = a.starAction
        Button(star.label.title, systemImage: star.label.icon) {
            actOnSelection { await $0.perform(star) }
        }
        .keyboardShortcut("l", modifiers: [.shift, .command])
        .disabled(!canTriage)

        Divider()

        Button("Archive", systemImage: "archivebox") { actOnSelection { await $0.archiveSelection() } }
            .keyboardShortcut("a", modifiers: [.control, .command])
            .disabled(isBlocked || !a.canArchive)
        // A PAIR, like the spam one below (GRE-481): ⌘⌫ inside the Trash puts the thread back rather
        // than re-trashing something already there, which was a silent no-op.
        let bin = a.trashAction
        Button(bin.label.title, systemImage: bin.label.icon) { actOnSelection { await $0.perform(bin) } }
            .keyboardShortcut(.delete, modifiers: .command)
            .disabled(!canTriage)
        // A PAIR, like Gmail's. One captured value supplies the caption AND the dispatch, so they
        // cannot disagree (see `SpamAction`).
        let spam = a.spamAction
        Button(spam.label.title, systemImage: spam.label.icon) {
            actOnSelection { await $0.perform(spam) }
        }
        .keyboardShortcut("j", modifiers: [.shift, .command])
        .disabled(!canTriage)

        Divider()

        // Hidden, not disabled, in Trash/Spam/Sent (GRE-392): a greyed "Move to" would still claim
        // the action exists there, which is the thing the founder's decision removes.
        if a.canMoveTo { Menu("Move to") { moveToItems(a) } }
        // ⇧⌘M (GRE-404): a submenu cannot carry a shortcut, so this item opens the toolbar's Move To
        // popover, with its filter field. The same request as the Gmail preset's `v`.
        if a.canMoveTo {
            Button("Move to…") { mailbox?.requestMoveTo() }
                .keyboardShortcut("m", modifiers: [.shift, .command])
                .disabled(isBlocked)
        }
        Menu("Label") { labelItems }.disabled(!canTriage)
        // Inbox-scoped, matching the row context menu (GRE-444). It used to be offered for any
        // selection here, so Categorize appeared live on an archived thread and did nothing useful.
        Menu("Categorize") { categorizeItems }.disabled(!a.canCategorize)

        Divider()

        // A useful escape hatch while the client is incomplete (GRE-442): whatever Farnsworth cannot
        // yet do to a message, Gmail can. Acts on the newest message in the pane, like reply.
        //
        // Built from `GmailLink`, the same value the per-message menu uses, so the two surfaces cannot
        // address different messages or drift on the `#all/` form and its `u/0` caveat.
        let gmailURL = Self.gmailURL(a)
        Button("Open in Gmail") {
            if let url = Self.gmailURL(self.actions) { NSWorkspace.shared.open(url) }
        }
        .keyboardShortcut("g", modifiers: [.control, .command])
        .disabled(gmailURL == nil)
        Button("Copy Gmail Link") {
            guard let url = Self.gmailURL(self.actions) else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(url.absoluteString, forType: .string)
        }
        .disabled(gmailURL == nil)
    }

    /// The Gmail web link for the message these commands act on, or nil when there is none on screen.
    private static func gmailURL(_ actions: MailboxActionAvailability) -> URL? {
        actions.newestMessageID.flatMap(GmailLink.url(messageID:))
    }

    /// Applies the destination AND removes the label you are moving out of — the distinction from
    /// `Label`, which is additive.
    ///
    /// The contents come from `MoveDestinations`, shared with the toolbar. This menu cannot host
    /// GRE-390's filter field (an `NSMenu` has nowhere to put one), so the two surfaces differ in
    /// presentation and in nothing else. They used to differ in CONTENT: this one had no spam entry.
    @ViewBuilder private func moveToItems(_ actions: MailboxActionAvailability) -> some View {
        let d = MoveDestinations.sections(labels: labels, viewing: mailbox?.selection,
                                          canMoveToInbox: actions.canMoveToInbox,
                                          spam: actions.spamAction)
        if !d.labels.isEmpty {
            Section("Labels") {
                ForEach(d.labels) { dest in
                    Button(dest.name) { perform(dest) }
                }
            }
        }
        Section("Mailboxes") {
            ForEach(d.mailboxes) { dest in
                Button(dest.name) { perform(dest) }
            }
        }
    }

    /// One dispatch point for a destination, so the menu bar and the toolbar cannot route the same
    /// entry to different actions.
    private func perform(_ destination: MoveDestination) {
        actOnSelection { await MoveDestinations.run(destination, onSelectionOf: $0) }
    }

    @ViewBuilder private var labelItems: some View {
        if labels.isEmpty {
            Text("No labels")
        } else {
            ForEach(labels) { label in
                Button(label.displayName) { actOnSelection { await $0.applyLabelToSelection(label) } }
            }
        }
    }

    @ViewBuilder private var categorizeItems: some View {
        ForEach(MailCategory.allCases, id: \.self) { category in
            Button(category.displayName) { act { await $1.recategorize($0, to: category) } }
        }
    }

    /// Every message action needs the same two things, a selected target (a conversation, or a message
    /// with threading off) and the focused mailbox, and nothing should run without both.
    private func act(_ body: @escaping (MailTarget, MailboxCoordinator) async -> Void) {
        guard let mailbox, let target = mailbox.selectedTarget else { return }
        Task { await body(target, mailbox) }
    }

    /// The selection-wide twin (GRE-194). The Message menu acts on what is SELECTED, which is one row
    /// ordinarily and several after a ⌘-click, so its items dispatch through here rather than through
    /// `act`, which can only ever name one. `act` remains for Categorize, the one item that genuinely
    /// takes a single target: Gmail's category tabs are per-message and Inbox-scoped, so there is no
    /// sensible batch form. Move to went through here too as of the same review.
    private func actOnSelection(_ body: @escaping (MailboxCoordinator) async -> Void) {
        guard let mailbox, !mailbox.selectedTargets.isEmpty else { return }
        Task { await body(mailbox) }
    }

    /// Both print items need the same thing: a conversation on screen, and no modal over it.
    private var canPrint: Bool {
        !isBlocked && (mailbox.map { !$0.reading.messages.isEmpty } ?? false)
    }

    private func exportConversation() {
        guard let (subject, messages, policy) = printable() else { return }
        ConversationPrinter.exportPDF(subject: subject, messages: messages, imagePolicy: policy)
    }

    /// Print the conversation on screen.
    ///
    /// Reads `reading`, not the selection: the pane and the selection are different conversations for
    /// the whole length of a body fetch (GRE-447), and printing what is NOT on screen would be the
    /// worst version of that bug.
    private func printConversation() {
        guard let (subject, messages, policy) = printable() else { return }
        ConversationPrinter.print(subject: subject, messages: messages, imagePolicy: policy)
    }

    /// What is on screen, as the printer wants it. One place, so Print and Export cannot ever render
    /// different conversations.
    ///
    /// One image policy for the whole page, remote only if EVERY message allows it
    /// (`PrintDocument.imagePolicy(for:)`). It used to be remote if ANY did, on the reasoning that a
    /// message never allowed referenced no image let through; that was wrong, since one document's CSP
    /// lets any https image in any message load (security review, 2026-12-08).
    private func printable() -> (String, [ReadingMessage], ImagePolicy)? {
        guard let mailbox, !mailbox.reading.messages.isEmpty else { return nil }
        return (mailbox.reading.subject, mailbox.reading.messages,
                PrintDocument.imagePolicy(for: mailbox.reading.messages))
    }

    /// Reply/reply-all/forward act on the NEWEST message in the pane (the GRE-197 ruling; with threading
    /// off, the one message shown), not on the selected target, which is why they do not go through `act`.
    /// Takes both the id and its account (fix round 1 on GRE-205 Task 8): `ComposeModel.Intent` carries
    /// the account alongside every message id it names now, and this is the one place all four of these
    /// menu items get it from.
    private func reply(_ intent: (String, String) -> ComposeModel.Intent) {
        guard let mailbox, let id = actions.newestMessageID, let accountId = actions.newestMessageAccountId
        else { return }
        mailbox.compose(intent(id, accountId))
    }
}

/// Help > Send Feedback… (GRE-580). A `View` for `openWindow`, as below.
struct SendFeedbackMenuItem: View {
    static let title = "Send Feedback…"
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        Button(Self.title) { openWindow(id: FeedbackView.windowID) }
    }
}

/// Help > Keyboard Shortcuts. A `View` so it can read `openWindow`, which `Commands` cannot.
private struct KeyboardShortcutsMenuItem: View {
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        Button("Keyboard Shortcuts") { openWindow(id: KeyboardShortcutsView.windowID) }
    }
}
