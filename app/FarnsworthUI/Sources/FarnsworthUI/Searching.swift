import Foundation
import MailStore

/// Seam for search (GRE-389). The app injects a live implementation wrapping the foundation `Search`
/// (hybrid local FTS5 + Gmail server, merged — it has existed since GRE-141); `FarnsworthUI` stays
/// `MailStore`-only and never imports GmailSync, the same wall as `BodyFetching`/`MutationFlushing`.
///
/// Returns matched MESSAGES, each carrying the account it was found in (GRE-205 bare-id scoping). It
/// returned bare thread ids until non-threaded mode, collapsing on the app-target side, which threw away
/// the per-message answer that mode needs; then it returned bare message ids, which a colliding id made
/// ambiguous (`CollidingTargetTests.testASearchHitInBListsOnlyBsRow`). Each list mode now derives its
/// rows from the same refs (`MailListModel.searchRows(messages:)`); the app target still ingests server
/// hits that were not local (see `SyncEngine.ingestMessages`).
public protocol Searching: Sendable {
    /// Matching messages, newest first. `localOnly` runs just the local FTS index (instant, no network,
    /// no ingest), which is what live-as-you-type uses; the full hybrid query, which can hit Gmail and
    /// write newly-found mail into the store, runs only on Enter.
    ///
    /// `accounts` has no default (GRE-205): before it existed, a search scoped to one account in the
    /// sidebar still reached every account's Gmail and every account's local mail, a silent wrong
    /// answer under a heading that named one mailbox.
    func search(_ query: String, localOnly: Bool, accounts: Set<String>) async throws -> SearchOutcome
}

/// What a search found, and whether it is all of it.
public struct SearchOutcome: Sendable, Equatable {
    /// Matching messages, newest first, each carrying the account it was found in (GRE-205 bare-id
    /// scoping): a bare id cannot say which of two accounts' colliding mail actually matched.
    public let messages: [MessageRef]

    /// The limit the search stopped at, or nil when every match is present.
    ///
    /// REPORTED, never inferred from a row count. The limit caps MESSAGES, and with threading on the rows
    /// are conversations, so a count comparison only fires when each matched message happens to land in
    /// a thread of its own. Over ordinary chatty threads, 200 messages across 60 conversations, the UI
    /// said "60 results" and the truncation was admitted nowhere (review, 2026-09-11). Carrying the number
    /// also means the one place that renders it does not have to keep its own copy of the limit in sync.
    public let truncatedAt: Int?

    /// Which accounts a hybrid (Enter) search could not reach, if any (GRE-205 fix wave I3). The other
    /// three account fan-outs (sync, flush, outbox) already surface this through
    /// `MailboxCoordinator.syncFailures`; a search's own fan-out had nowhere to put it and silently
    /// dropped the failing account's contribution, which HALVES a two-account "All Accounts" search
    /// with no sign anything went wrong. Defaulted to empty: `localOnly` (as-you-type) never fans out,
    /// so it never has anything to report here.
    public let failures: [AccountSyncFailure]

    public init(messages: [MessageRef], truncatedAt: Int? = nil, failures: [AccountSyncFailure] = []) {
        self.messages = messages
        self.truncatedAt = truncatedAt
        self.failures = failures
    }
}

/// No-op default for tests and previews.
public struct NoSearch: Searching {
    public init() {}
    public func search(_ query: String, localOnly: Bool, accounts: Set<String>) async throws -> SearchOutcome {
        SearchOutcome(messages: [])
    }
}
