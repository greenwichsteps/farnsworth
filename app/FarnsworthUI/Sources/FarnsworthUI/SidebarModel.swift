import Foundation
import MailStore

@MainActor
@Observable
public final class SidebarModel {
    public struct Section: Identifiable, Sendable, Equatable {
        public let id: String
        public let title: String
        public let items: [SidebarItem]
    }

    private let store: MailStore
    public private(set) var sections: [Section] = []
    /// The user labels as the sidebar draws them, nested by "/" (`LabelTree`). The "labels" section
    /// holds the same labels flattened in this order, for everything that reads a flat list.
    public private(set) var labelTree: [LabelNode] = []

    /// Each user label's Gmail colour, keyed by `UserLabel.id`, i.e. by (account, label id) (GRE-407).
    /// Read it through `colour(for:)`. A bare label id is not a key: two accounts' `Label_3` are two
    /// different labels with two different colours.
    ///
    /// A map beside the sections rather than a case on `SidebarItem`, deliberately. `SidebarItem` is
    /// pattern-matched in Go to Folder, `MoveDestinations`, the ⌘1-9 numbering, drag-and-drop and the
    /// row context menu; giving `.userLabel` a third associated value would touch every one of those
    /// to carry something only one view draws. What the swatch needs is a lookup, so it gets one.
    public private(set) var labelColors: [String: String] = [:]
    /// labelId -> unread count for sidebar badges: conversations with threading on, messages with it off
    /// (GRE-448 §8.2). Refreshed on each `load()`.
    ///
    /// Summed across every account in scope, which is right for SYSTEM labels: every account has an
    /// INBOX and the unified Inbox badge counts them all. It is wrong for a user label, whose id means a
    /// different label in each account; read those through `unreadCount(for:)`.
    public private(set) var unread: [String: Int] = [:]
    /// `UserLabel.id` -> that one account's unread count for the label.
    private var userUnread: [String: Int] = [:]
    /// Which count `unread` holds. `MailboxCoordinator.setListMode` sets it and then reloads.
    public var mode: ListMode = .conversations
    /// Which `loadCounts` call is the newest. Only the newest writes: an older one over another scope
    /// (the launch count, still reading when the user narrows the scope) does more reads, finishes last,
    /// and would otherwise leave the old scope's badges up until the next refresh (2026-11-02).
    private var countLoads = 0
    /// Every draft in scope (GRE-537), for the Drafts row: Gmail shows the TOTAL there, not an unread
    /// count. Read with the unread counts in `loadCounts`, under its newest-load guard.
    public private(set) var draftCount = 0
    /// Count of entries currently in the durable send outbox. Refreshed on each `load()`; the
    /// `.outbox` sidebar row shows only when this is non-zero.
    public private(set) var outboxCount = 0

    public init(store: MailStore) { self.store = store }

    /// The sidebar badge for one user label: its OWN account's unread mail carrying it, never another
    /// account's mail carrying a label that happens to share the id.
    public func unreadCount(for label: UserLabel) -> Int { userUnread[label.id] ?? 0 }

    /// A label row's badge. Folded, a parent carries its whole subtree's unread, so folding never
    /// hides unread mail; unfolded, each row counts only its own.
    public func unreadCount(for node: LabelNode, folded: Bool) -> Int {
        let own = unreadCount(for: node.label)
        guard folded else { return own }
        return node.descendants.reduce(own) { $0 + unreadCount(for: $1) }
    }

    /// One user label's Gmail colour.
    public func colour(for label: UserLabel) -> String? { labelColors[label.id] }

    /// The user's labels (id + name), from the "Labels" section — for the reading-pane "Move to" menu
    /// (GRE-388). Empty until `load()` has run.
    public var userLabels: [UserLabel] {
        sections.first { $0.id == "labels" }?.items.compactMap {
            if case .userLabel(let label) = $0 { return label }
            return nil
        } ?? []
    }

    /// System mailboxes in display order. Label-backed entries appear only if that label
    /// synced; `.allMail` is not a Gmail label (it is the absence of a folder) so it always shows;
    /// `.outbox` is client-local state (not a Gmail label) and shows only when non-empty.
    private enum SystemEntry {
        case label(id: String, name: String)
        case allMail
        case outbox
    }
    private static let systemOrder: [SystemEntry] = [
        .label(id: "INBOX", name: "Inbox"), .label(id: "STARRED", name: "Starred"),
        .label(id: "SENT", name: "Sent"), .outbox, .label(id: "DRAFT", name: "Drafts"), .allMail,
        .label(id: "IMPORTANT", name: "Important"), .label(id: "SPAM", name: "Spam"),
        .label(id: "TRASH", name: "Trash"),
    ]

    /// `accounts` has no default (GRE-205): a default is precisely what let this call `allLabels`
    /// bare while `unreadThreadCounts`/`unreadMessageCounts` below stayed unscoped and counted every
    /// account's mail. The sidebar listed one account's folders and badged every account's unread:
    /// the live defect this parameter closes.
    public func load(accounts: Set<String>) async {
        await loadMailboxes(accounts: accounts)
        await loadCounts(accounts: accounts)
    }

    /// The unread counts alone (overnight perf P5): one count per account, the costliest read in the
    /// app, so at launch `MailboxCoordinator.start` runs it AFTER the first list rather than in front
    /// of it. On a sync tick it still runs before the list, as on main (`refreshBadges`). The rows it
    /// badges come from `loadMailboxes`, which is cheap.
    public func loadCounts(accounts: Set<String>) async {
        // Read once, up front, as `MailListModel.load` does. A badge load already in flight (a triage
        // flush, a sync tick) that finishes after a mode switch must not write the old mode's counts.
        let mode = self.mode
        countLoads += 1
        let load = countLoads
        // GRE-384: which tabs each account splits out of its Inbox. Read from the account table on
        // every load, never kept here: Settings writes that table, and a copy on this model would go
        // stale the moment it did.
        let split = (try? await store.inboxSplit()) ?? .unsplit
        // One store read PER ACCOUNT, each scoped to that account alone, rather than one read over the
        // whole scope: the unified read groups by bare label id, so it summed two accounts' different
        // `Label_3`s into one number. Summing the per-account results gives exactly the unified system
        // counts back, because both counts are keyed on (account, thread) or on a message, so no item
        // is counted in two accounts. Cost: N scoped reads in place of one unscoped read; expected to
        // be comparable in total (each read is the same scan restricted to one account), inferred from
        // the query shape and NOT measured against `PerfBudgetTests`' 200k-message store.
        var counts: [String: Int] = [:]
        var perLabel: [String: Int] = [:]
        for account in accounts.sorted() {
            let one: [String: Int]
            switch mode {
            case .conversations: one = (try? await store.unreadThreadCounts(accounts: [account])) ?? [:]
            case .messages: one = (try? await store.unreadMessageCounts(accounts: [account])) ?? [:]
            }
            for (labelID, n) in one {
                counts[labelID, default: 0] += n
                perLabel[UserLabel.key(account: account, labelID: labelID)] = n
            }
        }
        // The Inbox badge counts what the Inbox SHOWS. Only when something in scope is split: otherwise
        // the label count already is that number, and skipping the extra query keeps the unsplit path
        // exactly what it was.
        if split.isSplit(in: accounts) {
            switch mode {
            case .conversations:
                counts["INBOX"] = (try? await store.unreadInboxThreadCount(accounts: accounts)) ?? 0
            case .messages:
                counts["INBOX"] = (try? await store.unreadInboxMessageCount(accounts: accounts)) ?? 0
            }
        }
        let drafts = (try? await store.draftCount(accounts: accounts)) ?? 0
        guard load == countLoads, mode == self.mode else { return }
        self.unread = counts
        self.userUnread = perLabel
        self.draftCount = drafts
    }

    /// Everything but the counts: which mailboxes, tabs and labels the sidebar lists, their colours,
    /// and the Outbox row. Cheap, and what the coordinator needs before it can pick or reload a list.
    public func loadMailboxes(accounts: Set<String>) async {
        let labels = (try? await store.allLabels(accounts: accounts)) ?? []
        let known = (try? await store.accounts()) ?? []
        let present = Set(labels.map(\.id))
        let split = (try? await store.inboxSplit()) ?? .unsplit
        let obCount = (try? await store.outboxCount(accounts: accounts)) ?? 0
        self.outboxCount = obCount

        let system: [SidebarItem] = Self.systemOrder.compactMap { entry in
            switch entry {
            case .label(let id, let name):
                return present.contains(id) ? .systemLabel(id: id, name: name) : nil
            case .allMail:
                return .allMail
            case .outbox:
                return obCount > 0 ? .outbox : nil
            }
        }

        // GRE-384: a tab row exists only while some account in scope splits that tab out of its Inbox;
        // none at all when no account is categorized (founder decision 2026-09-25). No Primary row:
        // a categorized account's Inbox IS its Primary.
        let categories = split.categories(in: accounts).map { SidebarItem.category($0) }

        let order = Dictionary(known.map { ($0.id, $0.sortIndex) }, uniquingKeysWith: { a, _ in a })
        let user = Self.disambiguate(labels.filter { $0.type == "user" }, accounts: known)
            .sorted {
                switch $0.name.localizedCaseInsensitiveCompare($1.name) {
                case .orderedAscending: return true
                case .orderedDescending: return false
                // Same name in two accounts: account order, the order the scope picker lists them in.
                case .orderedSame: return (order[$0.account] ?? .max, $0.account) < (order[$1.account] ?? .max, $1.account)
                }
            }
        // Nested by "/" as Gmail's sidebar nests them (2026-11-24). The section's flat items follow the
        // tree's drawing order, a child straight after its parent, so the Go menu's numbering and
        // every other flat reader list labels in the order the sidebar shows them.
        let tree = LabelTree.build(user)
        let userItems = LabelTree.flattened(tree).map { SidebarItem.userLabel($0) }

        // `uniquingKeysWith`, not `uniqueKeysWithValues` (GRE-205 fix wave C2): `labels` now spans
        // every account in scope, and a label's id is only unique WITHIN an account -- two accounts
        // holding a same-id coloured user label is the ordinary case, not a malformed response, so
        // this must never trap. `SyncEngine.reconcileLabels` carries the identical fix for the
        // identical reason ("a duplicate id on the wire would be a hard crash inside a sync rather
        // than a sync that fails"); this is that same rule at the sidebar's own read site.
        labelTree = tree
        labelColors = Dictionary(labels.compactMap { label in
            label.bgColor.map { (UserLabel.key(account: label.accountId, labelID: label.id), $0) }
        }, uniquingKeysWith: { _, latest in latest })
        sections = [
            Section(id: "system", title: "Mailboxes", items: system),
            Section(id: "categories", title: "Categories", items: categories),
            Section(id: "labels", title: "Labels", items: userItems),
        ].filter { !$0.items.isEmpty }
    }

    /// The one owner of "two visible labels share a name, so say whose each is".
    ///
    /// A label keeps its plain name unless another label IN SCOPE has the same name (compared
    /// case-insensitively, by lowercasing), in which case each gets its account's address. A shared
    /// id with different names is not a collision anyone can see, so it is left alone. The suffix is
    /// `suffix(for:)`, one function, so a per-account nickname can replace the address later.
    static func disambiguate(_ labels: [Label], accounts: [Account]) -> [UserLabel] {
        let collide = Dictionary(grouping: labels, by: { $0.name.lowercased() }).filter { $0.value.count > 1 }
        return labels.map { label in
            let clash = collide[label.name.lowercased()] != nil
            return UserLabel(account: label.accountId, labelID: label.id, name: label.name,
                             accountSuffix: clash ? suffix(for: label.accountId, accounts: accounts) : nil)
        }
    }

    /// What names an account beside a label: its address, or its id before the address is known.
    static func suffix(for account: String, accounts: [Account]) -> String {
        accounts.first { $0.id == account }?.email ?? account
    }
}
