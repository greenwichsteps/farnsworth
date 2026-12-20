import MailStore

/// A user label as the sidebar knows it: WHICH ACCOUNT'S label, not just which id.
///
/// Gmail assigns user-label ids per mailbox (`Label_3`, `Label_5`, ...), so two accounts routinely
/// hold DIFFERENT labels under the SAME id. The store has keyed labels by `(accountId, id)` since
/// GRE-205; this is that same identity carried up to the UI. A bare id here collapsed two accounts'
/// labels into one sidebar row, listed both accounts' mail under it, and let a drop apply the wrong
/// account's label.
public struct UserLabel: Hashable, Sendable, Identifiable {
    /// The account that owns the label. A message can only ever carry its own account's labels.
    public let account: String
    /// Gmail's id for the label, unique only WITHIN `account`.
    public let labelID: String
    /// Gmail's own name for the label, unchanged: what Rename pre-fills and what a duplicate check
    /// compares against.
    public let name: String
    /// Set only when another visible user label has the same name, so the two can be told apart.
    /// Chosen by `SidebarModel.disambiguate`, the one owner of that rule.
    public let accountSuffix: String?

    public init(account: String, labelID: String, name: String, accountSuffix: String? = nil) {
        self.account = account
        self.labelID = labelID
        self.name = name
        self.accountSuffix = accountSuffix
    }

    /// Unique across accounts, unlike `labelID`. `char(1)` separates the halves, matching the store's
    /// own `accountScopedKey`.
    public var id: String { Self.key(account: account, labelID: labelID) }
    public static func key(account: String, labelID: String) -> String { "\(account)\u{1}\(labelID)" }

    /// What every surface shows: the name, plus the account's address only when two visible labels
    /// share the name.
    public var displayName: String { accountSuffix.map { "\(name) (\($0))" } ?? name }
}

public enum SidebarItem: Hashable, Sendable {
    case systemLabel(id: String, name: String)
    case allMail
    case category(MailCategory)
    case userLabel(UserLabel)
    case outbox

    /// The item's SF Symbol, shared by the sidebar row and the Go menu. Both references put icons in
    /// their Go menu, and a second copy of this switch is how the glyphs drifted before.
    public var icon: String {
        switch self {
        case .systemLabel(let id, _):
            switch id {
            case "INBOX": return "tray"
            case "STARRED": return "star"
            case "SENT": return "paperplane"
            case "DRAFT": return "doc.text"
            // Gmail's own importance marker (the double chevron). It was `exclamationmark.circle`, which is the same glyph as Spam's
            // `exclamationmark.octagon` inside a container that is indistinguishable from the octagon
            // at the sidebar's 15pt rendering. Founder-reported 2026-09-15.
            case "IMPORTANT": return "chevron.forward.2"
            case "SPAM": return "exclamationmark.octagon"
            case "TRASH": return "trash"
            default: return "folder"
            }
        case .allMail: return "tray.full"
        case .category: return "square.grid.2x2"
        case .userLabel: return "tag"
        case .outbox: return "tray.and.arrow.up"
        }
    }

    /// The item's own display name, used by the sidebar, the toolbar title and the Go menu.
    ///
    /// Lives HERE rather than in each surface. A label has to title itself — the sidebar already
    /// carries the name the user sees — and `MailboxTitle` previously kept its own copy of this
    /// switch, which is the shape of duplication this codebase has been bitten by before (a
    /// hand-copied search cap that nothing bound to its original, mutated 200 -> 50 with the whole
    /// suite green).
    public var displayName: String {
        switch self {
        case .systemLabel(_, let name): return name
        case .userLabel(let label): return label.displayName
        case .allMail: return "All Mail"
        case .outbox: return "Outbox"
        case .category(let c): return c.displayName
        }
    }

    /// True for a row that appears and disappears on its own while the app runs, as opposed to one
    /// gated on what synced at launch. Only the Outbox does this: `SidebarModel` shows it while a send
    /// is queued and drops it when the queue drains.
    ///
    /// It matters because anything numbering the sidebar by position has to skip it, or the digits
    /// shift under the user mid-session — see `GoMenuNumbering`.
    public var isTransient: Bool { self == .outbox }
}

public extension SidebarItem {
    /// The accounts a list or search of this mailbox may read, within `accounts` (the scope).
    ///
    /// A user label belongs to ONE account, so its mailbox is that account's mail carrying it and
    /// never another account's mail that happens to carry a label with the same id. Everything else
    /// (system mailboxes, All Mail, categories) exists in every account and stays unified.
    func accounts(within accounts: Set<String>) -> Set<String> {
        if case .userLabel(let label) = self { return accounts.intersection([label.account]) }
        return accounts
    }
}
