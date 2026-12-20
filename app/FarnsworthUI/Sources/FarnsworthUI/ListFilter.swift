import Foundation

/// Narrowing the message list to unread or starred mail (GRE-204).
///
/// A VIEW filter, not a query: it runs over the rows the mailbox already produced. That keeps it
/// A-001-clean (nothing about it lives in Gmail's data model) and it keeps one list-building path
/// rather than a second family of store queries per mailbox. The cost is that it narrows what was
/// loaded rather than loading more, which matters only once list queries are paged — they are not.
///
/// Distinct from search on purpose, even though `SearchQuery` also understands `is:unread`. Search
/// replaces the list with results from everywhere; a filter narrows the mailbox you are looking at
/// and survives moving between mailboxes, which is what another Mac mail app's and Apple Mail's do.
public enum ListFilter: String, CaseIterable, Identifiable, Sendable {
    case all, unread, starred

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .all: return "All Mail in This Mailbox"
        case .unread: return "Unread Only"
        case .starred: return "Starred Only"
        }
    }

    /// The short form for the toolbar and the title line, where "All" needs no announcement.
    public var shortTitle: String? {
        switch self {
        case .all: return nil
        case .unread: return "Unread"
        case .starred: return "Starred"
        }
    }

    public var systemImage: String {
        switch self {
        case .all: return "line.3.horizontal.decrease.circle"
        case .unread, .starred: return "line.3.horizontal.decrease.circle.fill"
        }
    }

    /// Whether a row survives the filter.
    ///
    /// `keeping` is the current selection, and it is the whole reason this takes an argument. Opening
    /// an unread conversation MARKS IT READ (GRE-274), so under "Unread Only" the row you just opened
    /// would vanish from under you while you were reading it, taking the reading pane with it. Apple
    /// Mail keeps the selected message visible for exactly this reason. It leaves as soon as you move
    /// on, which is the behaviour people expect from a filter and not a surprise mid-read.
    public func keeps(_ row: MailRow, keeping selection: Set<MailTarget>) -> Bool {
        if selection.contains(row.id) { return true }
        switch self {
        case .all: return true
        case .unread: return row.isUnread
        case .starred: return row.isStarred
        }
    }

    public func apply(to rows: [MailRow], keeping selection: Set<MailTarget>) -> [MailRow] {
        guard self != .all else { return rows }
        return rows.filter { keeps($0, keeping: selection) }
    }
}
