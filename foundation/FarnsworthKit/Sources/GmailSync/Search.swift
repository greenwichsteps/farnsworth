import GmailAPI
import MailStore

public struct SearchResults: Sendable {
    public let matched: [Message]        // local FTS hits + server hits present in the store
    public let serverOnlyIDs: [String]   // server hits not yet in the store (B fetches on demand)
    /// Why Gmail's half did not answer, or nil when it did (GRE-585). The local half's hits are kept
    /// either way: a failed server half used to throw out of `run`, and `LiveSearch` then dropped the
    /// account's local hits with it, so the list emptied under "No results". Nil here means Gmail was
    /// asked and answered, which is the only case where an empty server half means "nothing there".
    public let serverError: (any Error)?

    public init(matched: [Message], serverOnlyIDs: [String], serverError: (any Error)? = nil) {
        self.matched = matched
        self.serverOnlyIDs = serverOnlyIDs
        self.serverError = serverError
    }
}

public struct Search: Sendable {
    /// Rank a search's union newest-first and cap it.
    ///
    /// Separate from `run` because the server-only half carries no date until it has been INGESTED, so
    /// only the caller — after the ingest — can rank the two halves against each other. `run` used to
    /// cap the union itself and could only order the local half, which silently discarded every
    /// server-only hit once local matches filled the budget.
    public static func ranked(_ messages: [Message], limit: Int) -> [Message] {
        // Ties break by id, matching `messages(inThread:)` and the SQL summary path. `sorted(by:)` is
        // not guaranteed stable, so without this, WHICH of two equal-dated messages survives the cut is
        // unspecified — and the cut is exactly where it would show.
        //
        // `prefix` traps on a negative limit, and this is public with no stated precondition — the same
        // argument that put a guard on `searchMessageIDs`, which this function did not get at the time.
        guard limit > 0 else { return [] }
        let ordered = messages.sorted {
            let l = $0.internalDate ?? .distantPast, r = $1.internalDate ?? .distantPast
            return l == r ? $0.id > $1.id : l > r
        }
        return Array(ordered.prefix(limit))
    }

    private let api: any GmailAPIClient
    private let store: MailStore
    /// Which mailbox this search's `api` speaks for (GRE-205). `LiveSearch` builds one `Search` per
    /// account in scope, each over that account's own credentials, so this is the account whose Gmail
    /// `api.searchMessageIDs` reaches and the account any server-only hit belongs under once ingested.
    ///
    /// **Deliberately NOT defaulted, unlike `SyncEngine`'s and `MutationFlusher`'s own `accountId`, and
    /// that divergence from the sibling convention is intentional: do not "fix" it back to match them.**
    /// `SyncEngine`'s defaulted `accountId` is literally the mechanism that mis-filed a search hit under
    /// the wrong account before this slice (see `ingestAndFetch` below). This type's only production
    /// caller is `LiveSearch.hybrid(for:)` in `app/Farnsworth`, the one target with NO test bundle, so a
    /// default here would trust that untested call site to remember to pass the right account, exactly
    /// the condition that let the `SyncEngine` default ship silently for as long as it did. Requiring
    /// every caller, including the CLI and this file's own tests, to name an account is the point.
    private let accountId: String

    public init(api: any GmailAPIClient, store: MailStore, accountId: String) {
        self.api = api
        self.store = store
        self.accountId = accountId
    }

    /// Hybrid search, capped. `limit` bounds BOTH halves: the local index and the server query each
    /// stop there, which in turn bounds the serial store reads below and the caller's ingest (I-4/I-5).
    ///
    /// Both halves are scoped to THIS account (GRE-205): the local half so the LIMIT is spent on this
    /// account's own matches rather than on whichever account's mail happens to sort newest across the
    /// whole store, and the server half because `api` already speaks for one account's Gmail and
    /// cannot be asked about another's.
    public func run(_ query: String, limit: Int = 200) async throws -> SearchResults {
        async let localTask = store.searchLocal(query, accounts: [accountId], limit: limit)
        async let serverTask = api.searchMessageIDs(query: query, limit: limit)
        let local = try await localTask
        // The server half failing is reported, not thrown (GRE-585): the local half already answered,
        // and its hits are what the user was looking at while typing. A LOCAL failure still throws,
        // since then neither half has anything to show.
        let serverIDs: [String]
        var serverError: (any Error)?
        do { serverIDs = try await serverTask } catch { serverIDs = []; serverError = error }

        var byID = Dictionary(local.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var serverOnly: [String] = []
        for id in serverIDs where byID[id] == nil {
            // Scoped to THIS account: a bare `message(id:)` can answer from a DIFFERENT account's row
            // sharing the same id (Gmail ids are time-derived, not random, so a collision is reachable),
            // which would wrongly treat a hit as already local and skip ingesting it under the account
            // that actually found it.
            if let m = try await store.message(id: id, accountId: accountId) { byID[id] = m }   // e.g. body-only match, present locally
            else { serverOnly.append(id) }
        }
        // Each half is ALREADY capped at `limit` by its own query, and the union is deliberately NOT
        // capped here. It was, and it silently dropped every server-only hit whenever local matches
        // saturated the cap: `byID` holds only messages that exist locally, so a server-only id has no
        // date, cannot take part in this ordering, and fell off the end of a `limit - matched.count`
        // budget that had already reached zero. The newest hit in the mailbox — mail Gmail found and
        // the user is looking for — vanished with nothing indicating truncation.
        //
        // The union can only be ranked once the server-only messages have been INGESTED and have
        // dates, so capping it belongs to the caller, after that (see `LiveSearch`).
        let matched = byID.values.sorted { ($0.internalDate ?? .distantPast) > ($1.internalDate ?? .distantPast) }
        return SearchResults(matched: matched, serverOnlyIDs: serverOnly, serverError: serverError)
    }

    /// Ingest hits `run` found on the server but not yet locally, and read them back (GRE-205).
    ///
    /// This is the one place `Search` constructs a `SyncEngine`, and the reason `accountId` exists at
    /// all: the engine's `accountId` decides which mailbox an ingested message is stamped under, and it
    /// used to be built with none, `SyncEngine(api: api, store: store)`, defaulting to
    /// `Account.migratedID`. With one account that default was merely redundant; with two it is a
    /// MISPAIRING, because a hit `run` found in the SECOND account's mailbox would be written into the
    /// store stamped as the FIRST account's mail. Passing `self.accountId` through is what makes the
    /// engine agree with the search that found the hit.
    ///
    /// Best-effort for the same reason `LiveSearch` always was: a transient ingest failure should not
    /// fail the whole search, only leave that one hit unresolved (silently absent from the return, and
    /// retried on the next search that happens to name it again).
    public func ingestAndFetch(_ ids: [String]) async throws -> [Message] {
        guard !ids.isEmpty else { return [] }
        let engine = SyncEngine(api: api, store: store, accountId: accountId)
        try? await engine.ingestMessages(ids: ids)
        try? await engine.completeThreadsNewlySeen(fromMessageIDs: ids)
        var out: [Message] = []
        for id in ids { if let m = try await store.message(id: id, accountId: accountId) { out.append(m) } }
        return out
    }
}
