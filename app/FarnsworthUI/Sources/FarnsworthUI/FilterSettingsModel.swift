import Foundation
import MailStore

/// Settings > Filters (GRE-203's UI half).
///
/// The foundation has been able to list, create, edit and delete Gmail's server-side filters since
/// July and has never had a surface. Filters are the "Gmail API done right" differentiator an IMAP
/// client structurally cannot offer, and until now they were reachable only from the CLI.
@MainActor
@Observable
public final class FilterSettingsModel {
    public private(set) var filters: [MailFilterSpec] = []
    /// The account's blocks (GRE-577), split out of the same list by `BlockFilter.address(of:)` and
    /// sorted by address: shown in their own section with Unblock, never again among `filters`.
    public private(set) var blockedSenders: [MailFilterSpec] = []
    /// User label id -> name, for describing what a filter does and for the label picker.
    public private(set) var labelNames: [String: String] = [:]
    public private(set) var isLoading = false
    public private(set) var busy = false
    public private(set) var error: String?
    /// Whether `error` came from listing or from a write (GRE-514 final review item 1): pressing Retry
    /// after a failed SAVE or DELETE used to call `retry()`, which just re-lists, and a list that then
    /// succeeds cleared the error -- the pane read as resolved even though the write itself was never
    /// retried and never happened. `nil` exactly when `error` is nil; kept as one fact with `error`
    /// rather than a second Bool, so the two can never read as "an error, but no source."
    public enum ErrorSource: Equatable { case list, write }
    public private(set) var errorSource: ErrorSource?
    /// True once a list has completed, so the pane can tell "no filters" from "not asked yet".
    public private(set) var hasLoaded = false
    /// The pane's own empty-state rule (GRE-514), made testable without SwiftUI: a list that FAILED is
    /// not the same as a list that came back genuinely empty, so this is false whenever `error` is set
    /// even though `hasLoaded` is already true by then (`reload(for:)` sets it unconditionally, success
    /// or failure, so the pane can stop showing its initial spinner either way).
    public var showsEmptyState: Bool { hasLoaded && error == nil && filters.isEmpty && blockedSenders.isEmpty }

    private let store: MailStore
    private let filtering: any FilterManaging
    /// Which account this pane lists and writes (GRE-511 Task 2). The picker's selection since Task 4;
    /// `SettingsView` still supplies the first account at construction.
    public private(set) var accountId: String
    /// Every account signed in, for the picker (GRE-511 Task 4). Empty until the first `load()`.
    public private(set) var accounts: [Account] = []
    /// Bumped by every call that wants `filters`/`labelNames`/`accounts` to reflect a particular
    /// account (`load`, `selectAccount`, and `write`'s own trailing reload, all funnelled through
    /// `reload(for:)`), so a fetch that resolves after a NEWER one started knows to drop its stale
    /// result rather than overwrite state a later request already applied (GRE-511 Task 4 fix round 1,
    /// same reasoning as `LabelSettingsModel.generation`).
    private var generation = 0
    /// The account most recently asked for -- set synchronously, at the very top of `reload(for:)`,
    /// before any await (GRE-511 Task 4 fix round 2; see `LabelSettingsModel.requestedAccountId` for
    /// the full reasoning). `load()` (including `write`'s own trailing reload) reloads THIS, not
    /// `accountId`: `accountId` only updates once a fetch WINS the generation race, so while a switch's
    /// fetch is still in flight, `accountId` still reads the OLD account, and a write's trailing reload
    /// that reloaded IT would target the stale account, win the generation race for it, and silently
    /// revert the picker. Pinned by
    /// `testAWritesTrailingReloadTargetsTheRequestedAccountNotTheAdoptedOne`.
    private var requestedAccountId: String

    /// Told the account after every write this pane makes (GRE-577 review M5), so the mailbox's
    /// Block/Unblock captions forget what they believed about that account's filters.
    private let onFiltersChanged: (String) -> Void

    public init(store: MailStore, filtering: any FilterManaging = NoFilterManaging(), accountId: String,
                onFiltersChanged: @escaping (String) -> Void = { _ in }) {
        self.onFiltersChanged = onFiltersChanged
        self.store = store
        self.filtering = filtering
        self.accountId = accountId
        self.requestedAccountId = accountId
    }

    /// Fetched from Gmail each time, not read from the store: there is no `filter` table, because a
    /// filter is not mail and nothing local queries one (GRE-203's own decision).
    ///
    /// `[accountId]` rather than the coordinator's scope (GRE-205): `filtering` now takes the account
    /// per call (GRE-511 Task 2), so these label names caption only the filters of the ONE account this
    /// pane is showing. See `LabelSettingsModel.load()` for the same reasoning, including why this
    /// reloads `requestedAccountId` rather than `accountId` (fix round 2).
    public func load() async {
        await reload(for: requestedAccountId)
    }

    /// The picker's action (GRE-511 Task 4): see `reload(for:)` for the protections this goes through.
    public func selectAccount(_ id: String) async {
        await reload(for: id)
    }

    /// The pane's Retry button (GRE-514), shown beside a list failure. Reloads the requested account,
    /// the same as `load()`: there is no separate "retry state" to track, since `reload(for:)` already
    /// runs unconditionally and reports whatever it finds through `error`/`filters`.
    public func retry() async {
        await load()
    }

    /// Fetches `accountId`'s filters and, only if nothing newer has superseded this call while it was
    /// in flight, adopts them -- `accountId` itself included. `load()`'s own trailing reload (inside
    /// `write`) and `selectAccount` both go through here (GRE-511 Task 4 fix round 1, mirroring
    /// `LabelSettingsModel.reload(for:)`; see it for why fetching before adopting matters on its own,
    /// independent of the generation check). `requestedAccountId` is set FIRST, synchronously, before
    /// the fetch (fix round 2).
    private func reload(for accountId: String) async {
        requestedAccountId = accountId
        generation += 1
        let mine = generation
        isLoading = true
        let fetched = await fetch(for: accountId)
        guard mine == generation else { return }
        // A read cut short (the window closed, or a newer read replaced it) says nothing about Gmail:
        // keep what is on screen rather than showing "CancellationError" as a failure (live, 2026-11-09).
        // Cut short before anything was ever shown, the spinner stays (review L7, 2026-11-11): with
        // neither a list nor a spinner the pane was blank until the window became active again, and
        // the next read starts then.
        if fetched.cancelled { isLoading = !hasLoaded; return }
        isLoading = false
        hasLoaded = true
        self.accountId = accountId
        apply(fetched)
    }

    private struct Fetched {
        let accounts: [Account]
        let labelNames: [String: String]
        let filters: [MailFilterSpec]?
        let errorMessage: String?
        var cancelled = false
    }

    private func fetch(for accountId: String) async -> Fetched {
        let known = (try? await store.accounts()) ?? []
        let labels = (try? await store.allLabels(accounts: [accountId])) ?? []
        let names = Dictionary(uniqueKeysWithValues:
            labels.filter { $0.type == "user" }.map { ($0.id, $0.name) })
        do {
            let listed = try await filtering.list(accountId: accountId)
            return Fetched(accounts: known, labelNames: names, filters: listed, errorMessage: nil)
        } catch {
            if error is CancellationError || Task.isCancelled || (error as? URLError)?.code == .cancelled {
                return Fetched(accounts: known, labelNames: names, filters: nil, errorMessage: nil, cancelled: true)
            }
            return Fetched(accounts: known, labelNames: names, filters: nil,
                           errorMessage: error.localizedDescription)
        }
    }

    /// A failed fetch must not leave a DIFFERENT account's filters on screen (GRE-511 final review
    /// item 1): `accountId` and `labelNames` above are always the account just fetched, so a failure
    /// that left `filters` holding the PREVIOUS account's list would show, say, account A's filters
    /// captioned with B's label names under a picker reading B. Clearing `filters` here keeps the
    /// picker, the list and `labelNames` all describing the one account this pane is showing -- an
    /// empty list plus the surfaced error, never a stale one.
    private func apply(_ fetched: Fetched) {
        accounts = fetched.accounts
        labelNames = fetched.labelNames
        if let filters = fetched.filters {
            let blocks = filters.filter { BlockFilter.address(of: $0) != nil }
            self.blockedSenders = blocks.sorted {
                (BlockFilter.address(of: $0) ?? "") < (BlockFilter.address(of: $1) ?? "")
            }
            self.filters = filters.filter { BlockFilter.address(of: $0) == nil }
            error = nil
            errorSource = nil
        } else {
            filters = []
            blockedSenders = []
            error = fetched.errorMessage
            errorSource = .list
        }
    }

    /// `spec.accountId`, not the model's current `accountId` (matching `save`/`delete` below): the pane
    /// stamps a filter being composed with the account the New Filter sheet was opened for
    /// (`FilterSettingsPane`'s `MailFilterSpec(accountId: model.accountId)`), and that sheet is closed
    /// on an account switch, so reading the spec's own account rather than re-capturing the model's
    /// keeps one fact with one owner instead of two copies that could drift.
    public func create(_ spec: MailFilterSpec) async {
        guard spec.isComplete else { return }
        await write(account: spec.accountId) { try await self.filtering.create(spec, accountId: spec.accountId) }
    }

    /// Goes back to the account the filter was LISTED from, not wherever the picker has since moved:
    /// `list(accountId:)` stamps every `MailFilterSpec` with its own account, so a filter opened from B
    /// and saved after switching to A must still write B, or the edit would land on a different
    /// mailbox's filter set (spec 3.5).
    public func save(_ spec: MailFilterSpec) async {
        guard spec.isComplete, let id = spec.id else { return }
        await write(account: spec.accountId) { try await self.filtering.edit(id: id, accountId: spec.accountId, to: spec) }
    }

    /// Same reasoning as `save`: the filter's own account, not the model's current one.
    public func delete(_ spec: MailFilterSpec) async {
        guard let id = spec.id else { return }
        await write(account: spec.accountId) { try await self.filtering.delete(id: id, accountId: spec.accountId) }
    }

    /// Unblock from Settings (GRE-577): deleting the block's own filter, through the same write path
    /// as Delete so a failure is reported the GRE-514 way. No confirmation: unblocking restores, it
    /// does not destroy anything (the GRE-481 rule), and mail already in Spam stays there.
    public func unblock(_ spec: MailFilterSpec) async {
        guard BlockFilter.address(of: spec) != nil else { return }
        await delete(spec)
    }

    /// Every write surfaces its error and re-lists afterwards.
    ///
    /// Re-listing is not optional here the way it is for labels: Gmail has no update endpoint, so an
    /// edit is a create followed by a delete and the filter comes back with a DIFFERENT id. A local
    /// mutation of the array would leave the pane holding an id Gmail no longer has.
    ///
    /// A failed write's error must survive that trailing reload (GRE-514): `apply` sets `error = nil`
    /// on a reload that itself succeeds, which used to erase the write's own failure the moment the
    /// re-list came back clean, and the pane reported a save that never happened as if it had gone
    /// fine. This re-applies the write's own error after `load()` returns, rather than changing what a
    /// SUCCESSFUL reload does to `error` (which must still clear a PRIOR error, and must still surface
    /// its own failure when the write itself succeeded but the re-list did not).
    ///
    /// Re-applying `writeError` is guarded by `requestedAccountId` being UNCHANGED since this write
    /// started (GRE-514 fix round 1, controller finding): the picker is not disabled while a write is in
    /// flight, so a switch (`selectAccount`) can run and complete entirely while `body()` (the network
    /// call) is still in flight. Because `load()`'s trailing reload always targets whatever
    /// `requestedAccountId` reads AT THE TIME IT RUNS -- not whatever it was when this write started --
    /// a switch that lands during `body()` makes this write's OWN reload retarget itself to the NEW
    /// account and (correctly, on its own terms) win its own generation race there, which means a bare
    /// `mine == generation` check is not enough: this reload can be perfectly "not superseded" and still
    /// have nothing to do with the account this `writeError` was produced for. Comparing
    /// `requestedAccountId` before and after is the direct question -- did the picker move at all while
    /// this write was in progress -- rather than the indirect one of whether some OTHER reload also ran.
    ///
    /// `errorSource = .write` is set in the SAME branch as `error = writeError` (GRE-514 final review
    /// item 1, one fact one owner): the pane's Retry re-lists, which is exactly the wrong thing to offer
    /// for a write failure -- a list that then succeeds would clear this error and read as "fixed" when
    /// the save or delete itself was never retried at all.
    ///
    /// **Guarded by `errorSource == nil` here too (GRE-512 spec 3.5): the rule is that the error source
    /// is `.list` whenever the filters on screen did NOT come from a successful list.** `load()` just
    /// above is `reload(for:)`, which sets `errorSource` to `nil` on a successful fetch and to `.list`
    /// on a failed one (`apply`). If THAT reload itself failed, `errorSource` already reads `.list` and
    /// `filters` is empty -- there is still nothing on screen this write's own error could be layered
    /// over, and Retry (which re-lists) is the only thing that can fix that, so it must stay offered.
    /// Before this guard, a write whose OWN trailing reload also failed still stamped `errorSource =
    /// .write` unconditionally (whenever the picker had not moved), hiding Retry over a list that was
    /// never successfully read at all.
    private func write(account: String, _ body: @escaping () async throws -> Void) async {
        let requestedAtStart = requestedAccountId
        busy = true
        defer { busy = false }
        var writeError: String?
        do {
            try await body()
        } catch {
            writeError = error.localizedDescription
        }
        // Success or failure: either way the menus' belief about this account's filters is suspect
        // (a failed edit can still have created its replacement).
        onFiltersChanged(account)
        await load()
        if let writeError, requestedAccountId == requestedAtStart, errorSource == nil {
            error = writeError
            errorSource = .write
        }
    }
}
