import FarnsworthUI
import GmailAPI
import GmailSync
import MailStore

/// The app's live implementation of FarnsworthUI's `Searching` (GRE-389).
///
/// Reports matched messages, each carrying its own account (GRE-205 bare-id scoping), and leaves the
/// rows to the UI (GRE-448 §8.1). It used to collapse the matches to threads here, which suited a
/// thread-only list and threw away what non-threaded mode needs. The collapse now lives in
/// `FarnsworthUI` as `SearchCollapse`, applied only with threading on.
///
/// **One `Search` per account (GRE-205), fanned out over the accounts actually in scope.** This used to
/// hold a single silent-token `api` built from the migrated account's credentials, so a search never
/// reached a second account's Gmail at all regardless of what the sidebar's scope said, so a search under
/// "All Accounts" silently returned the first account's results. Each account's `Search` is built from
/// that account's own credentials, the same pattern `LiveSync`/`LiveOutbox` already use.
struct LiveSearch: Searching {
    /// How many matches a search will surface. A mail search is a "find the one I mean" tool, not an
    /// export: past a couple of hundred rows the list is not the right instrument, and every extra id
    /// costs a store read, an ingest and another read (review I-4/I-5).
    static let resultLimit = 200

    let auth: AccountAuth
    let store: MailStore

    /// One account's part of a hybrid search: a hit, or the news that its Gmail half failed while its
    /// local half still answered (GRE-585). One array, because `AccountFanOut.collect` returns one.
    private enum Contribution: Sendable {
        case hit(Message)
        case gmailFailed(AccountFanOut.Failure)
    }

    /// A hybrid `Search` scoped to one account's own Gmail.
    private func hybrid(for accountId: String) async -> Search {
        let oauth = await auth.oauth(for: accountId)
        let api = LiveGmailAPI(tokenProvider: SilentTokenProvider(oauth: oauth), account: accountId)
        return Search(api: api, store: store, accountId: accountId)
    }

    func search(_ query: String, localOnly: Bool, accounts: Set<String>) async throws -> SearchOutcome {
        if localOnly {
            // Typing: local FTS only, scoped to every account in scope in ONE query. No network, no
            // ingest, instant and free, and it works offline. Capped: an unbounded prefix match built a
            // summary per hit, which the review measured at ~64k summaries and seconds per keystroke on
            // a 200k mailbox (I-5).
            let matched = try await store.searchLocal(query, accounts: accounts, limit: Self.resultLimit)
            // `>=`, not `>`: the query itself is capped, so a full page is indistinguishable from
            // "there were more". Claiming truncation on an exact-fit page over-reports by at most one
            // page; the alternative under-reports silently, which is the defect being fixed.
            //
            // Each hit carries ITS OWN account (GRE-205 bare-id scoping), read off the matched
            // `Message` row rather than assumed: a bare id handed to the list could resolve to a
            // DIFFERENT account's same-id mail (`CollidingTargetTests`).
            return SearchOutcome(messages: matched.map { MessageRef(accountId: $0.accountId, id: $0.id) },
                                 truncatedAt: matched.count >= Self.resultLimit ? Self.resultLimit : nil)
        }

        // Enter: the full hybrid query, fanned out over every account IN SCOPE, each through its own
        // credentials (GRE-205). **In "All Accounts" this is N Gmail round trips, one per account, not
        // one.** That is the honest price of not returning the first account's results under a heading
        // that promises every account's, and the parent design listed this exact cost as an open question,
        // and this is the answer it settled on: correctness over one round trip. An account outside the
        // current scope is skipped entirely inside the fan-out body, so narrowing the sidebar to one
        // account also narrows how many Gmail calls a search makes.
        //
        // Failures are per-account, matching `LiveFlush`/`LiveOutbox`: a token problem on one account
        // must not fail the whole search, only that account's contribution to it. They ride back in
        // `SearchOutcome.failures` now (GRE-205 fix wave I3) rather than being discarded here --
        // `MailboxCoordinator` is what threads them into `syncFailures`, the same place the other three
        // fan-outs land, so one expired token no longer silently halves an "All Accounts" search.
        let (contributions, thrown) = await AccountFanOut(store: store).collect { account -> [Contribution] in
            guard accounts.contains(account.id) else { return [] }
            let hybrid = await self.hybrid(for: account.id)
            // `Search` runs local and server in parallel and reports server hits that are NOT in the
            // store separately.
            let results = try await hybrid.run(query, limit: Self.resultLimit)
            // Gmail's half failed but the local half answered (GRE-585): keep the local hits AND say
            // the account could not be searched. Throwing here instead dropped the local hits too, and
            // the list emptied under "No results", which is a different and false statement.
            if let serverError = results.serverError {
                return results.matched.map(Contribution.hit)
                    + [.gmailFailed(AccountFanOut.Failure(account: account, error: serverError))]
            }

            // Founder's call (2026-09-09): SHOW server-only hits rather than count or omit them. They
            // have to be pulled in first, since a thread row cannot be built from a message that is not local
            // (`message.threadId` is a NOT NULL FK). This is why searching writes to the store: mail
            // that was only on Gmail becomes local, and then also appears in All Mail and its labels.
            // Correct under A-001 (the store is a cache of Gmail), but a real side effect of a
            // read-shaped action.
            //
            // Gmail matches MESSAGES, not threads, so this can ingest 1 message of a 12-message thread
            // and nothing would ever backfill the other 11: `incrementalDelta` only moves forward. The
            // thread would be permanently partial, showing a message count of 1 and the oldest LOCAL
            // subject, and it would join All Mail in that state (GRE-433, filed as review I-6).
            //
            // `ingestAndFetch` closes it via `completeThreadsNewlySeen`, and only for threads the store
            // had never seen, so a synced mailbox pays nothing extra. Best-effort inside `Search`
            // itself: if a fetch fails, the hit is simply absent from the return rather than failing the
            // whole search. Under-reporting beats reporting nothing.
            guard !results.serverOnlyIDs.isEmpty else { return results.matched.map(Contribution.hit) }
            let ingested = try await hybrid.ingestAndFetch(results.serverOnlyIDs)
            return (results.matched + ingested).map(Contribution.hit)
        }
        let perAccount = contributions.compactMap { if case .hit(let m) = $0 { m } else { nil } }
        let failures = thrown + contributions.compactMap { if case .gmailFailed(let f) = $0 { f } else { nil } }

        // The union is capped HERE, across every account's contribution, because this is the first
        // point at which every hit has a date. Ranked newest-first so a truncated search keeps the head
        // of the order the list will show. Each ranked `Message` still carries its own `accountId`
        // (GRE-205 bare-id scoping), since `perAccount` is a flat union over several accounts' own hits.
        return SearchOutcome(messages: Search.ranked(perAccount, limit: Self.resultLimit)
                                 .map { MessageRef(accountId: $0.accountId, id: $0.id) },
                             truncatedAt: perAccount.count > Self.resultLimit ? Self.resultLimit : nil,
                             failures: failures.map(AccountSyncFailure.init))
    }
}
