import Foundation

/// The `nextPageToken` loop every Gmail list endpoint shares, written once (GRE-518 item 1).
///
/// There were four copies (`listAllMessageIDs`, `history`, `searchMessageIDs`, `listDrafts`), none with
/// a guard. A response handing back a token already followed would have spun forever, in the sync
/// paths as well as in drafts, and the token went into the URL unencoded.
///
/// **A stall THROWS, it never returns what it has.** A partial `history` would let the caller advance
/// its cursor past changes it never applied, and a partial full-sync listing would drop mail: both are
/// silent losses, where an error is retried on the next sync.
enum GmailPaging {
    /// A catastrophe bound, not a budget: 5,000 pages of 500 is 2.5 million items, an order of
    /// magnitude past any mailbox this app has met (the founder's is 134k messages, 269 pages).
    static let maxPages = 5_000

    /// Calls `page` with nil, then with each token it returns, until it returns nil or "".
    ///
    /// `page` fetches with the token and returns the response's `nextPageToken`. A caller with its own
    /// stopping rule (a search's result cap) returns nil to stop early.
    static func forEachPage(maxPages: Int = maxPages,
                            _ page: (_ token: String?) async throws -> String?) async throws {
        var token: String?
        var followed = Set<String>()
        for _ in 0 ..< maxPages {
            guard let next = try await page(token), !next.isEmpty else { return }
            // Any token seen before means the listing has turned back on itself: a cycle of one (the
            // same token again) or longer. Following it can only fetch pages already fetched.
            guard followed.insert(next).inserted else { throw GmailError.pagingStalled }
            token = next
        }
        throw GmailError.pagingStalled
    }

    /// `&pageToken=<token>`, or "" for the first page.
    ///
    /// The strict RFC 3986 unreserved set, not `urlQueryAllowed`, which lets `&` and `=` through (they
    /// split the query) and `+` (which a server reads as a space).
    static func tokenParameter(_ token: String?) -> String {
        guard let token else { return "" }
        return "&pageToken=" + queryValue(token)
    }

    /// Any value placed in a query string, strictly encoded (the page token, the search query, a header
    /// name). One owner, so no caller reaches for `urlQueryAllowed` again (review 2026-09-28, C6).
    static func queryValue(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: unreserved) ?? value
    }

    private static let unreserved = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
}
