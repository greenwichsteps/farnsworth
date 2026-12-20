import Foundation
import MailStore

/// Where a search looks (GRE-202). Another Mac mail app's own toggle, and Gmail's web search has the same idea
/// under its "All Mail" dropdown.
public enum SearchScope: Hashable, Sendable, CaseIterable, Identifiable {
    case allMail
    case currentMailbox

    public var id: Self { self }
}

/// Turning a typed query plus a scope into the query that is actually run.
///
/// Both halves of the hybrid search take the SAME string — the local parser understands `label:` and
/// Gmail understands it natively — so scoping is a query transformation rather than a second code
/// path through the store and a third through the API. That is the whole reason it is a `label:`
/// prefix and not a parameter.
public enum ScopedSearch {
    /// The query to run. A scope of `.allMail`, or a mailbox that cannot be expressed as a label,
    /// returns the query untouched.
    ///
    /// The label goes in by ID, which `searchLocal` matches as well as a name. Quoted, because a user
    /// label may contain spaces and `label:Work Urgent` would otherwise be a label plus a stray word.
    public static func query(_ typed: String, scope: SearchScope, mailbox: SidebarItem?) -> String {
        guard scope == .currentMailbox, let id = labelID(for: mailbox) else { return typed }
        return "label:\"\(id)\" \(typed)"
    }

    /// What to call the scope in the control. The mailbox's own name, so it reads as a place rather
    /// than as a setting.
    public static func title(for scope: SearchScope, mailbox: SidebarItem?) -> String {
        switch scope {
        case .allMail: return "All Mail"
        case .currentMailbox: return mailbox?.displayName ?? "This Mailbox"
        }
    }

    /// Where a search with this scope from this mailbox actually looks, by name: the mailbox when it
    /// can be scoped to, else All Mail, the same rule `query` applies. The toolbar title says it.
    public static func place(scope: SearchScope, mailbox: SidebarItem?) -> String {
        title(for: isAvailable(for: mailbox) ? scope : .allMail, mailbox: mailbox)
    }

    /// Whether scoping means anything here. All Mail has no label to scope to, and neither does the
    /// Outbox, which is not Gmail state at all — offering the toggle there would be offering a choice
    /// with one outcome.
    public static func isAvailable(for mailbox: SidebarItem?) -> Bool { labelID(for: mailbox) != nil }

    static func labelID(for mailbox: SidebarItem?) -> String? {
        switch mailbox {
        case .systemLabel(let id, _): return id
        case .userLabel(let label): return label.labelID
        case .category(let category): return category.labelID
        case .allMail, .outbox, nil: return nil
        }
    }
}
