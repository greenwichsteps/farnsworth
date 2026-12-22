import Foundation
import MailStore
import os

/// Writing to Spotlight (GRE-578).
///
/// A seam for the reason `Notifying` is one: `CSSearchableIndex` is a system service that a test must
/// never write to. The app target's `LiveSpotlightIndex` is the only thing that touches it; tests use a
/// fake. `FarnsworthUI` decides WHAT goes in and WHEN.
public protocol SpotlightIndexing: Sendable {
    /// Add or replace these items (by identifier).
    func index(_ items: [SpotlightItem]) async throws
    func delete(identifiers: [String]) async throws
    /// Every item of one account (its domain, `SpotlightIdentity.domain(for:)`).
    func deleteAccount(_ accountId: String) async throws
    /// Every item this app ever put in Spotlight: the switch went off.
    func deleteAll() async throws
}

/// "Show mail in Spotlight" (GRE-578): one switch for every account, on by default (founder,
/// 2026-11-06). Presentation state on this Mac, A-001-clean.
public enum SpotlightSetting {
    public static let storageKey = "showMailInSpotlight"
    public static let defaultValue = true
    public static let title = "Show mail in Spotlight"
    public static let caption = "Find messages by subject, sender or preview in Spotlight. Spam, Trash and drafts are left out."

    /// Read fresh every time: the switch lives in the Settings window, the indexer in the background.
    public static func isEnabled(_ defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: storageKey) as? Bool ?? defaultValue
    }
}

/// Where `SpotlightIndexState` is kept: a `UserDefaults`, wrapped so it can cross into the indexer
/// actor. `@unchecked` because `UserDefaults` is documented thread-safe but not declared `Sendable`.
public struct SpotlightStateStorage: @unchecked Sendable {
    let defaults: UserDefaults
    public init(_ defaults: UserDefaults) { self.defaults = defaults }
    public static var standard: SpotlightStateStorage { SpotlightStateStorage(.standard) }
}

/// What the indexer remembers between launches (GRE-578). UserDefaults, not the mail store: it is a
/// fact about a system cache on this Mac, never about the mail (A-001).
struct SpotlightIndexState: Codable, Equatable {
    static let storageKey = "spotlightIndexState"

    /// The oldest (date, id) the backfill has handed to Spotlight; nil before the first page.
    var cursor: IndexCursor?
    /// Every message the store held when tracking began has been offered once. From then on only the
    /// change log moves anything.
    var backfillDone = false
    /// Accounts that may have items, so removing one (even while the app was not running) deletes
    /// its domain.
    var accounts: Set<String> = []
    /// Anything at all may be in Spotlight, so turning the switch off knows whether to delete.
    var mayHoldItems = false
    /// How the items in Spotlight were written; nil is the first format (typed `public.email-message`).
    /// Optional so a state saved by an older build still decodes.
    var itemFormat: Int?

    /// Raise when `SpotlightItem.searchableItem()` changes what it writes: 2 is Farnsworth's own content
    /// type (2026-11-09); 3 adds the sender as keywords; 4 titles a result "Sender · Subject" and leads
    /// its description with the date (both 2026-11-10). An index written in an older format starts its
    /// backfill again, which rewrites every item under the same identifier.
    static let currentItemFormat = 5   // 5: sign-in codes hidden (GRE-594)

    /// A state whose items predate `currentItemFormat` restarts the backfill; true when it changed.
    mutating func upgradeItemFormat() -> Bool {
        guard (itemFormat ?? 1) < Self.currentItemFormat else { return false }
        itemFormat = Self.currentItemFormat
        if mayHoldItems {
            cursor = nil
            backfillDone = false
        }
        return true
    }

    static func load(_ storage: SpotlightStateStorage) -> SpotlightIndexState {
        guard let data = storage.defaults.data(forKey: storageKey),
              let state = try? JSONDecoder().decode(SpotlightIndexState.self, from: data) else { return SpotlightIndexState() }
        return state
    }

    func save(_ storage: SpotlightStateStorage) {
        if let data = try? JSONEncoder().encode(self) { storage.defaults.set(data, forKey: Self.storageKey) }
    }
}

/// Keeps Spotlight in step with the store (GRE-578).
///
/// Two sources of work, both bounded to `batchSize` messages in memory at a time:
/// - the store's change log (`MailStore.pendingIndexChanges`), which every write path feeds because
///   SQLite records it; each recorded message is read again and indexed if it still belongs in
///   Spotlight, deleted from Spotlight if not;
/// - the backfill, once per store (and again after the switch is turned back on): every message the
///   store held before tracking began, newest first.
///
/// An actor, so none of it runs on the main thread. `step()` does one round; `run()` repeats it for
/// the life of the process. A Spotlight error leaves the round's changes unacknowledged and the cursor
/// where it was, so the same round is tried again after `failurePause`.
public actor SpotlightIndexer {
    static let log = Logger(subsystem: "com.greenwichsteps.farnsworth", category: "spotlight")

    /// Batches run back to back this many times (the newest 5,000 messages at the default size),
    /// then `pause` apart, so indexing a large store never competes with the app for long.
    static let burst = 10
    static let pause: Duration = .seconds(1)
    static let idlePoll: Duration = .seconds(2)
    static let failurePause: Duration = .seconds(30)

    enum StepOutcome: Equatable { case idle, more, failed }

    private let store: MailStore
    private let index: any SpotlightIndexing
    private let defaults: SpotlightStateStorage
    private let isEnabled: @Sendable () -> Bool
    private let batchSize: Int
    private let sleep: @Sendable (Duration) async -> Void
    private let now: @Sendable () -> Date
    /// Bumped each time the off path runs, so an open that was waiting while it ran knows its write is late
    /// (GRE-784, security review of 861c2d54): an actor's methods interleave at every `await`.
    private var offGeneration = 0
    /// Whether THIS process has created the store's change-log triggers.
    private var tracking = false

    public init(store: MailStore, index: any SpotlightIndexing, defaults: SpotlightStateStorage = .standard,
                isEnabled: @escaping @Sendable () -> Bool = { SpotlightSetting.isEnabled() },
                batchSize: Int = 500,
                sleep: @escaping @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) },
                now: @escaping @Sendable () -> Date = Date.init) {
        self.store = store; self.index = index; self.defaults = defaults; self.isEnabled = isEnabled
        self.batchSize = batchSize; self.sleep = sleep; self.now = now
    }

    /// Start recording changes now, if the switch is on. Called right after the store opens and
    /// BEFORE the launch sync, so what that sync changes is recorded too.
    public func prepare() async {
        guard isEnabled() else { return }
        await startTracking()
    }

    /// Steps for ever (until cancelled): back to back while there is work, then waits for the store or
    /// the switch to change.
    public func run() async {
        var busy = 0
        while !Task.isCancelled {
            let generation = store.changeGeneration
            let enabled = isEnabled()
            switch await step() {
            case .more:
                busy += 1
                if busy >= Self.burst { await sleep(Self.pause) }
            case .failed:
                busy = 0
                await sleep(Self.failurePause)
            case .idle:
                busy = 0
                while !Task.isCancelled, store.changeGeneration == generation, isEnabled() == enabled {
                    await sleep(Self.idlePoll)
                }
            }
        }
    }

    /// One round. Internal so tests drive it directly.
    func step() async -> StepOutcome {
        var state = SpotlightIndexState.load(defaults)
        guard isEnabled() else { return await turnedOff(state) }
        if state.upgradeItemFormat() {
            state.save(defaults)
            Self.log.info("Spotlight items predate format \(SpotlightIndexState.currentItemFormat); writing them again")
        }
        do {
            if !tracking {
                try await store.startTrackingIndexChanges()
                tracking = true
            }
            let known = Set(try await store.accounts().map(\.id))
            for gone in state.accounts.subtracting(known).sorted() {
                try await index.deleteAccount(gone)
                state.accounts.remove(gone)
                state.save(defaults)
            }
            if !reconciled, state.mayHoldItems {
                // Once a launch, before the first drain (GRE-594): the change log lives only while the
                // app runs, so a message trashed, marked spam or made a draft just before a quit kept
                // its item. Deleting an id Spotlight never held is harmless.
                let excluded = try await store.excludedFromIndexing().map(SpotlightIdentity.identifier(for:))
                for start in stride(from: 0, to: excluded.count, by: 1000) {
                    try await index.delete(identifiers: Array(excluded[start..<min(start + 1000, excluded.count)]))
                }
                Self.log.info("Spotlight launch check removed up to \(excluded.count) excluded items")
            }
            reconciled = true
            let drainedFullBatch = try await drain(known: known, state: &state)
            let backfillMore = try await backfill(state: &state)
            return drainedFullBatch || backfillMore ? .more : .idle
        } catch {
            Self.log.error("Spotlight indexing failed, retrying: \(String(describing: error), privacy: .private)")
            return .failed
        }
    }

    /// A click on a Spotlight result for `ref`: true when the message is still one Spotlight should
    /// hold, so the app opens it. Otherwise its item is stale (deleted, or moved to Spam, Trash or
    /// Drafts since, and not yet drained) and is removed now.
    ///
    /// A failed READ proves nothing about the message, so it opens nothing and deletes nothing
    /// (review M3): only a successful read that finds the message gone or excluded removes the item.
    public func resultOpened(_ ref: MessageRef) async -> Bool {
        let found: [MessageSummary]
        do {
            found = try await store.messageSummaries(refs: [ref], accounts: [ref.accountId])
        } catch {
            Self.log.error("Spotlight result could not be read: \(String(describing: error), privacy: .private)")
            return false
        }
        if let message = found.first, SpotlightPolicy.isIndexable(message) { return true }
        try? await index.delete(identifiers: [SpotlightIdentity.identifier(for: ref)])
        return false
    }

    // MARK: - Rounds

    /// Whether this launch has removed what the last one may have left (`step`).
    private var reconciled = false

    private func startTracking() async {
        guard !tracking else { return }
        do {
            try await store.startTrackingIndexChanges()
            tracking = true
        } catch {
            Self.log.error("Spotlight change tracking did not start: \(String(describing: error), privacy: .private)")
        }
    }

    /// The switch is off: stop recording, empty Spotlight if it may hold anything, and forget the
    /// backfill so turning it on again starts over.
    private func turnedOff(_ state: SpotlightIndexState) async -> StepOutcome {
        offGeneration += 1
        if tracking {
            // Only once it really stopped (review M4): a failed stop keeps `tracking` so the next round
            // tries again, rather than leaving triggers recording into a table nothing drains.
            do {
                try await store.stopTrackingIndexChanges()
                tracking = false
            } catch {
                Self.log.error("Spotlight change tracking did not stop, retrying: \(String(describing: error), privacy: .private)")
                return .failed
            }
        }
        if state.mayHoldItems {
            do { try await index.deleteAll() } catch {
                Self.log.error("Spotlight delete-all failed, retrying: \(String(describing: error), privacy: .private)")
                return .failed
            }
            Self.log.info("Spotlight index removed (switch off)")
        }
        if state != SpotlightIndexState() { SpotlightIndexState().save(defaults) }
        // Which mail was opened goes with the items it ranked (GRE-784).
        SpotlightUsage.forget(defaults)
        return .idle
    }

    /// Up to `batchSize` recorded changes. True when the batch was full (there may be more).
    private func drain(known: Set<String>, state: inout SpotlightIndexState) async throws -> Bool {
        let changes = try await store.pendingIndexChanges(limit: batchSize)
        guard !changes.isEmpty else { return false }
        // A removed account's messages are covered by its domain delete above.
        let refs = changes.map(\.ref).filter { known.contains($0.accountId) }
        let present = try await store.messageSummaries(refs: refs, accounts: known)
        let items = present.filter(SpotlightPolicy.isIndexable).map(SpotlightItem.init)
        let kept = Set(items.map(\.identifier))
        let removed = refs.map(SpotlightIdentity.identifier(for:)).filter { !kept.contains($0) }
        try await write(items, state: &state)
        if !removed.isEmpty { try await index.delete(identifiers: removed) }
        try await store.acknowledgeIndexChanges(changes)
        return changes.count == batchSize
    }

    /// One backfill page. True while the backfill has more to do.
    private func backfill(state: inout SpotlightIndexState) async throws -> Bool {
        guard !state.backfillDone else { return false }
        let page = try await store.messageSummariesForIndexing(olderThan: state.cursor, limit: batchSize)
        try await write(page.filter(SpotlightPolicy.isIndexable).map(SpotlightItem.init), state: &state)
        if page.count < batchSize {
            state.backfillDone = true
            Self.log.info("Spotlight backfill complete")
        } else if let last = page.last, let date = last.date {
            state.cursor = IndexCursor(date: date, id: last.id)
        }
        state.save(defaults)
        return !state.backfillDone
    }

    /// Records that Spotlight may now hold these accounts' items BEFORE writing them, so a crash in
    /// between can only over-delete later, never leave items nothing knows to remove.
    private func write(_ items: [SpotlightItem], state: inout SpotlightIndexState) async throws {
        guard !items.isEmpty else { return }
        let accounts = Set(items.compactMap { SpotlightIdentity.ref(fromIdentifier: $0.identifier)?.accountId })
        if !state.mayHoldItems || !accounts.isSubset(of: state.accounts) {
            state.mayHoldItems = true
            state.accounts.formUnion(accounts)
            state.save(defaults)
        }
        let usage = SpotlightUsage.load(defaults)
        try await index.index(items.map { $0.usedAt(usage.lastUsed($0.identifier)) })
    }
}

extension SpotlightIndexer: SpotlightUsageRecording {
    /// `target` was opened (GRE-784): each of its messages Spotlight holds is written again marked as used
    /// now, and remembered so later rewrites keep the mark. A conversation marks every message of it that
    /// Spotlight holds, since a search can find any of them. Off, nothing is written or remembered. A
    /// failure is logged and dropped: ranking is not worth a retry loop, and the next open tries again.
    public func opened(_ target: MailTarget) async {
        guard isEnabled() else { return }
        let generation = offGeneration
        let account = target.accountId
        do {
            let refs: [MessageRef]
            switch target {
            case .message(_, let id):
                refs = [MessageRef(accountId: account, id: id)]
            case .thread(_, let id):
                refs = try await store.messages(inThread: id, accountId: account)
                    .map { MessageRef(accountId: account, id: $0.id) }
            }
            let items = try await store.messageSummaries(refs: refs, accounts: [account])
                .filter(SpotlightPolicy.isIndexable).map(SpotlightItem.init)
            // The switch may have gone off while the store was read.
            guard !items.isEmpty, isEnabled(), generation == offGeneration else { return }
            var usage = SpotlightUsage.load(defaults)
            let at = now()
            for item in items { usage.record(item.identifier, at: at) }
            usage.save(defaults)
            var state = SpotlightIndexState.load(defaults)
            try await write(items, state: &state)
            // Or while Spotlight took the write, after the off path had deleted everything: that path
            // does not run again until the switch changes, so this write would stay. Undo it here.
            if !isEnabled() || generation != offGeneration {
                try await index.delete(identifiers: items.map(\.identifier))
                SpotlightUsage.forget(defaults)
            }
        } catch {
            Self.log.error("Spotlight use not recorded: \(String(describing: error), privacy: .private)")
        }
    }
}
