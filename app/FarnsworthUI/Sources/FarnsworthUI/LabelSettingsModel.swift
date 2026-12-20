import Foundation
import MailStore

/// Settings > Labels (GRE-192's UI, and GRE-217's write half).
///
/// The foundation for all of this has been built, tested and live-verified since July and August and
/// has never had a surface: `LabelManager` can create, rename and delete, and `users.labels.update`
/// can set colour and visibility. This is the pane, and the model is separate from it so the rules
/// are tested without SwiftUI.
///
/// Reads come from the STORE, not from Gmail. The label set is synced (GRE-485 reconciles it on
/// launch and on an explicit sync), so a round trip here would be slower and could disagree with the
/// sidebar drawn from the same rows.
@MainActor
@Observable
public final class LabelSettingsModel {
    public struct Row: Identifiable, Equatable, Sendable {
        public let id: String
        /// Which account this row belongs to (GRE-511 Task 4 fix round 1). A label id is unique only
        /// within one mailbox, so a write that targets an EXISTING row takes this ROW (see
        /// `rename`/`setColour`/`setVisibility`/`delete`) and uses this field directly, rather than
        /// re-looking the id up in the model's CURRENT `rows` -- which, if the picker has since moved
        /// to a different account, would find that account's own same-id row instead (fix round 2,
        /// controller finding: a bare-id re-lookup is hollow the moment `rows` itself has switched).
        public let accountId: String
        public let name: String
        /// Gmail's stored background, or nil for a label the user never coloured.
        public let background: String?
        public let inLabelList: LabelVisibility.InLabelList
        public let inMessageList: LabelVisibility.InMessageList
    }

    /// A row's identity for `busy`: a label id is unique only within one mailbox (see `Row.accountId`),
    /// so a bare id here would show account B's row busy while a write to account A's same-id row was
    /// still in flight (GRE-511 leftovers). Pinned by `SettingsAccountPickerTests.testBusyIsPerAccount`.
    private struct RowKey: Hashable { let accountId: String; let id: String }

    public private(set) var rows: [Row] = []
    /// The (account, id) pairs with a write in flight, so a row can disable itself without freezing the
    /// whole pane -- and without freezing a DIFFERENT account's same-id row either. See `isBusy(_:)`.
    private var busy: Set<RowKey> = []
    /// What went wrong, in the interface's voice. Cleared by the next successful write.
    public private(set) var error: String?
    /// Set while a create is in flight, which has no id to key `busy` on yet.
    public private(set) var isCreating = false

    private let store: MailStore
    private let labels: any LabelManaging
    /// Which account this pane lists and writes (GRE-511 Task 2). The picker's selection since Task 4;
    /// `SettingsView` still supplies the first account at construction.
    public private(set) var accountId: String
    /// Every account signed in, for the picker (GRE-511 Task 4). Empty until the first `load()`.
    public private(set) var accounts: [Account] = []
    /// Bumped by every call that wants `rows`/`accounts` to reflect a particular account (`load`,
    /// `selectAccount`, and `write`'s own trailing reload, all funnelled through `reload(for:)`), so a
    /// fetch that resolves after a NEWER one started knows to drop its stale result rather than
    /// overwrite state a later request already applied (GRE-511 Task 4 fix round 1; a write's trailing
    /// reload for the account it just wrote can otherwise land AFTER the picker has already moved on
    /// and switched to a same-id row in a different account -- pinned by
    /// `testALateFetchForTheOldAccountDoesNotOverwriteANewerSwitch`).
    private var generation = 0
    /// The account most recently asked for -- set synchronously, at the very top of `reload(for:)`,
    /// before any await (GRE-511 Task 4 fix round 2). `accountId` above is the ADOPTED account: it
    /// only updates once a fetch WINS the generation race, so while a switch's fetch is still in
    /// flight, `accountId` still reads the OLD account. `load()` (including `write`'s own trailing
    /// reload) reloads THIS, `requestedAccountId`, not `accountId`: reloading the adopted account
    /// would target whatever was last APPLIED, which is exactly the stale value while a switch is
    /// pending -- a write's trailing reload could then win the generation race for the OLD account and
    /// silently snap the picker back to it. Controller repro: gate the new account's fetch, call
    /// `selectAccount` on it, call `load()`, release -- `accountId` reverted to the account `load()`
    /// (wrongly) targeted. Pinned by
    /// `testAWritesTrailingReloadTargetsTheRequestedAccountNotTheAdoptedOne`.
    private var requestedAccountId: String
    /// Test-only: awaited right before a fetch for this account returns, so a test can hold one
    /// account's fetch open while a different one completes. `MailStore` has no seam for a slow READ
    /// the way `LabelManaging` has one for a slow WRITE, so this stands in for one. Always nil in
    /// production.
    var fetchGate: ((String) async -> Void)?

    public init(store: MailStore, labels: any LabelManaging = NoLabelManaging(), accountId: String) {
        self.store = store
        self.labels = labels
        self.accountId = accountId
        self.requestedAccountId = accountId
    }

    /// USER labels only. A system mailbox cannot be renamed, recoloured or deleted — Gmail refuses —
    /// so offering it here would be offering something that cannot work.
    ///
    /// `[accountId]` rather than the coordinator's scope (GRE-205): this pane writes through
    /// `LabelManaging`, which now takes the account per call (GRE-511 Task 2), so it lists and writes
    /// exactly the ONE account it is showing rather than mixing every account's rows into one list.
    /// Reloads whatever account was most recently REQUESTED, not whatever is currently ADOPTED -- see
    /// `requestedAccountId` (GRE-511 Task 4 fix round 2). This is what `write`'s own trailing reload
    /// calls, so a write on account A that finishes while a switch to B is still loading reloads B (the
    /// requested account), not A (the merely still-adopted one).
    public func load() async {
        await reload(for: requestedAccountId)
    }

    /// The picker's action (GRE-511 Task 4): see `reload(for:)` for the protections this goes through.
    public func selectAccount(_ id: String) async {
        await reload(for: id)
    }

    /// Fetches `accountId`'s rows and, only if nothing newer has superseded this call while it was in
    /// flight, adopts them -- `accountId` itself included. `load()`'s own trailing reload (inside
    /// `write`) and `selectAccount` both go through here, which is what makes every fix apply uniformly
    /// rather than needing to be re-derived per caller (GRE-511 Task 4 fix round 1).
    ///
    /// `requestedAccountId` is set FIRST, synchronously, before the fetch (fix round 2): `load()` reads
    /// it, so a later call must see this account as "requested" even while this call is still awaiting
    /// its own fetch.
    ///
    /// Fetching before ADOPTING (`self.accountId`) matters on its own, independent of the generation
    /// check: Swift does not preempt an actor-isolated method that has not yet reached its own await,
    /// so a write already dispatched against the OLD account (queued on this same `@MainActor`, but not
    /// yet run) gets no turn to run until THIS method itself suspends. Mutating `accountId` before that
    /// suspension would let this call win that race and show the queued write a `rows` array already
    /// switched to the new account.
    private func reload(for accountId: String) async {
        requestedAccountId = accountId
        generation += 1
        let mine = generation
        let (known, computed) = await fetch(for: accountId)
        guard mine == generation else { return }
        self.accountId = accountId
        accounts = known
        rows = computed
    }

    private func fetch(for accountId: String) async -> (accounts: [Account], rows: [Row]) {
        let known = (try? await store.accounts()) ?? []
        let all = (try? await store.allLabels(accounts: [accountId])) ?? []
        let computed = all
            .filter { $0.type == "user" }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            .map {
                Row(id: $0.id, accountId: accountId, name: $0.name, background: $0.bgColor,
                    inLabelList: LabelVisibility.InLabelList(rawValue: $0.labelListVisibility ?? "")
                        ?? .show,
                    inMessageList: LabelVisibility.InMessageList(rawValue: $0.messageListVisibility ?? "")
                        ?? .show)
            }
        await fetchGate?(accountId)
        return (known, computed)
    }

    /// Whether this row has a write in flight (GRE-511 leftovers): keyed by (account, id), not the bare
    /// id, so a same-id row in a DIFFERENT account never reports busy for a write it has nothing to do
    /// with.
    public func isBusy(_ row: Row) -> Bool {
        busy.contains(RowKey(accountId: row.accountId, id: row.id))
    }

    /// What is wrong with this name right now, for the field to say before anything is sent.
    public func problem(with name: String, renaming: String? = nil) -> LabelNameRules.Problem? {
        LabelNameRules.problem(with: name, existing: rows.map { (id: $0.id, name: $0.name) },
                              renaming: renaming)
    }

    public func create(name: String) async {
        let account = accountId
        guard problem(with: name) == nil else { return }
        isCreating = true
        defer { isCreating = false }
        await write { try await self.labels.create(name: LabelNameRules.normalised(name), accountId: account) }
    }

    /// Every write on an EXISTING row takes the `Row` the pane already holds, not a bare id (GRE-511
    /// Task 4 fix round 2, controller finding): a bare id, re-looked up against the model's CURRENT
    /// `rows`, is hollow the moment the picker has moved on -- Gmail assigns label ids per mailbox, so
    /// the id can (and in the fixtures deliberately does) name a DIFFERENT label in whatever account
    /// `rows` now shows. Taking the row itself means `row.accountId`, stamped when THIS row was
    /// fetched, travels with the call no matter what the model's `accountId` does afterward. Pinned by
    /// `testARowStampedWithADifferentAccountSendsItsOwnAccountRegardlessOfTheModelsCurrentPick`.
    ///
    /// A parent's rename carries its sublabels, parent first, as the mailbox's Rename does: Gmail renames
    /// one label at a time, so "Work" alone would leave "Work/Urgent" at the top level. A refused parent
    /// rename throws before any sublabel moves.
    public func rename(_ row: Row, to name: String) async {
        guard problem(with: name, renaming: row.id) == nil else { return }
        let newName = LabelNameRules.normalised(name)
        // Matched on account AND id: a label id is unique only within one mailbox, and `tree` is the
        // account the pane lists now, which may not be the row's (review 2026-12-01). A row from
        // another account finds no node here, so only the row itself is renamed.
        let below = Self.node(row.id, account: row.accountId, in: tree)?.descendants ?? []
        await write(key: RowKey(accountId: row.accountId, id: row.id)) {
            try await self.labels.rename(id: row.id, accountId: row.accountId, to: newName)
            for child in below {
                // Every sublabel's name starts with the parent's (any case), so swap that prefix.
                let rest = child.name.dropFirst(row.name.count)
                try await self.labels.rename(id: child.labelID, accountId: row.accountId, to: newName + rest)
            }
        }
    }

    /// A row as the label dialogs and `LabelTree` take it.
    public func userLabel(_ row: Row) -> UserLabel {
        UserLabel(account: row.accountId, labelID: row.id, name: row.name)
    }

    /// The listed labels as the sidebar nests them, for "Nest label under" and for a parent's rename.
    public var tree: [LabelNode] { LabelTree.build(rows.map(userLabel)) }

    private static func node(_ id: String, account: String, in nodes: [LabelNode]) -> LabelNode? {
        for n in nodes {
            if n.label.labelID == id, n.label.account == account { return n }
            if let found = node(id, account: account, in: n.children) { return found }
        }
        return nil
    }

    public func setColour(_ row: Row, background: String) async {
        await write(key: RowKey(accountId: row.accountId, id: row.id)) {
            try await self.labels.setColour(id: row.id, accountId: row.accountId, background: background)
        }
    }

    public func setVisibility(_ row: Row, inLabelList: LabelVisibility.InLabelList,
                              inMessageList: LabelVisibility.InMessageList) async {
        await write(key: RowKey(accountId: row.accountId, id: row.id)) {
            try await self.labels.setVisibility(id: row.id, accountId: row.accountId, inLabelList: inLabelList,
                                                inMessageList: inMessageList)
        }
    }

    /// Destructive and NOT undoable: Gmail's `labels.delete` removes the label from every message it
    /// was on, and nothing restores that. The pane confirms before calling this.
    public func delete(_ row: Row) async {
        await write(key: RowKey(accountId: row.accountId, id: row.id)) {
            try await self.labels.delete(id: row.id, accountId: row.accountId)
        }
    }

    /// Every write goes through here so three things cannot be forgotten separately: the row is
    /// marked busy, the error is surfaced rather than swallowed, and the list is re-read afterwards.
    /// The foundation writes the store itself, so the re-read is local and cheap.
    private func write(key: RowKey? = nil, _ body: @escaping () async throws -> Void) async {
        if let key { busy.insert(key) }
        defer { if let key { busy.remove(key) } }
        do {
            try await body()
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
        await load()
    }
}
