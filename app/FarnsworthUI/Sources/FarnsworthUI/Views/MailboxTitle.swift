import Foundation
import MailStore

/// What the toolbar's title slot says (GRE-432): the mailbox name over the list column, and a line of
/// detail under it — Apple Mail's "Inbox / 10 messages".
///
/// Pure, so it can be tested. A toolbar restructure is otherwise declarative placement that only a
/// screenshot can judge, and this is the one part with decisions in it.
///
/// It is also where search state lands (GRE-436). `LiveSearch` truncates newest-first and NOTHING
/// else in the UI admits that, so a broad search silently shows a slice of its matches; this slot is
/// the cheapest honest place to say so. The limit arrives from the search itself via
/// `SearchResults.truncatedAt` — this file does not know the number and must not keep a copy.
public struct MailboxTitle: Equatable, Sendable {
    public let name: String
    public let detail: String

    public static func of(selection: SidebarItem?, rowCount: Int, isSearching: Bool,
                          truncatedAt: Int?, mode: ListMode,
                          activity: MailboxCoordinator.SearchActivity = .idle,
                          query: String = "", filter: ListFilter = .all,
                          moreBeyond: Bool = false, searchPlace: String? = nil,
                          gmailFailed: Bool = false) -> MailboxTitle {
        // What the last ATTEMPT did outranks what the rows are, because it is the only thing the user
        // cannot see for themselves. A failed search leaves the previous rows untouched by design, so
        // without this line the screen is identical to nothing having happened (GRE-436).
        switch activity {
        case .running:
            return MailboxTitle(name: isSearching ? "Search" : selection.map(displayName) ?? "",
                                detail: "Searching…")
        case .failed:
            return MailboxTitle(name: isSearching ? "Search" : selection.map(displayName) ?? "",
                                detail: "Search failed")
        case .idle:
            break
        }
        if isSearching {
            // Not the mailbox's name: what is on screen is the search. Where it looked goes in the
            // detail, as Apple Mail's "Inbox, 98 results", because the scope button is the only other
            // place that says it (founder, 2026-11-05).
            if gmailFailed {
                return MailboxTitle(name: "Search", detail: localOnlyDetail(rowCount, truncatedAt: truncatedAt))
            }
            return MailboxTitle(name: "Search",
                                detail: searchDetail(rowCount, truncatedAt: truncatedAt, query: query,
                                                     place: searchPlace))
        }
        // A filter hides mail, so the count alone is a lie by omission: "3 conversations" in an Inbox
        // holding forty is indistinguishable from an Inbox holding three. Naming the filter is what
        // separates them, and it is the same argument as search's "No results for ..." (GRE-436).
        // The list is paged (founder-approved 2026-09-28), so a full page is a floor, not a total:
        // "300 conversations" over a Spam of 4,000 would be the same lie by omission.
        let counted = countDetail(rowCount, mode: mode, moreBeyond: moreBeyond)
        let detail = filter.shortTitle.map { "\(counted), \($0.lowercased())" } ?? counted
        return MailboxTitle(name: selection.map(displayName) ?? "", detail: detail)
    }

    private static func searchDetail(_ count: Int, truncatedAt: Int?, query: String, place: String?) -> String {
        // "No results" reads as a sentence, so the place ends it; a count leads with it, as Mail does.
        if count == 0 && truncatedAt == nil {
            // Naming the query is what separates "your search found nothing" from "this mailbox is
            // empty", which were the same empty pane before (GRE-436, item 1).
            let none = query.isEmpty ? "No results" : "No results for “\(query)”"
            return place.map { "\(none) in \($0)" } ?? none
        }
        let counted: String
        // At the limit the row count is not the truth — it is a floor on a number we never learned.
        // The SEARCH says whether it was truncated; this used to compare the row count against the
        // limit, which counted threads against a message cap and so almost never fired.
        if let limit = truncatedAt { counted = "first \(limit) matches" }
        else { counted = count == 1 ? "1 result" : "\(count) results" }
        guard let place else { return counted.prefix(1).uppercased() + counted.dropFirst() }
        return "\(place), \(counted)"
    }

    /// The search's Gmail half failed and only this Mac's copy answered (GRE-585). "No results for ..."
    /// would claim Gmail was asked and found nothing, so the count says where it came from instead.
    /// The place and query are left out to keep the line short; the failure is the news.
    private static func localOnlyDetail(_ count: Int, truncatedAt: Int?) -> String {
        let counted: String
        if let limit = truncatedAt { counted = "First \(limit) matches on this Mac only" }
        else if count == 0 { counted = "No results on this Mac" }
        else { counted = (count == 1 ? "1 result" : "\(count) results") + " on this Mac only" }
        return counted + ". Couldn't search Gmail."
    }

    /// Names what the rows ARE (GRE-448 §8.2). The threaded list used to say "N messages" over
    /// conversation rows; each mode now counts in its own unit.
    private static func countDetail(_ count: Int, mode: ListMode, moreBeyond: Bool = false) -> String {
        let (one, many) = mode == .conversations ? ("conversation", "conversations") : ("message", "messages")
        if moreBeyond {
            // Only the loaded rows are counted, and there may be older mail past them.
            return count == 0 ? "No \(many) loaded" : "\(count)+ \(many)"
        }
        switch count {
        case 0: return "No \(many)"
        case 1: return "1 \(one)"
        default: return "\(count) \(many)"
        }
    }

    /// Delegates to `SidebarItem.displayName` — the item's OWN name, never a second copy of the map.
    private static func displayName(_ item: SidebarItem) -> String { item.displayName }
}
