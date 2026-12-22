import Foundation
import GmailAPI
import MailStore
import os
import Synchronization

public enum BackfillOutcome: Sendable, Equatable {
    case complete
    /// `refused`: chunks Gmail turned away even after retries. A pass with refusals made no progress
    /// for a reason that passes; only one with none is a stall (correctness review L3, 2026-11-11).
    case incomplete(fetched: Int, refused: Int = 0)
}

public final class SyncEngine: Sendable {
    private let api: any GmailAPIClient
    private let store: MailStore
    /// Which account this engine syncs (GRE-205). One engine per account, each with its OWN `api`
    /// built from that account's credentials — the pairing is the whole contract, because every
    /// write below files what `api` returned under this id.
    ///
    /// Defaulted so every existing caller and test is unchanged while there is one account.
    private let accountId: String
    /// New mail before history (GRE-584): the backfill and the new-mail check take turns per account.
    private let traffic: SyncTraffic
    /// Where a pass keeps its listing for the next pass to reuse. Nil lists afresh every pass, as
    /// tests and the developer CLI expect; the app passes `.shared`.
    private let listings: BackfillListings?

    public init(api: any GmailAPIClient, store: MailStore, accountId: String = Account.migratedID,
                traffic: SyncTraffic = .shared, listings: BackfillListings? = nil) {
        self.api = api
        self.store = store
        self.accountId = accountId
        self.traffic = traffic
        self.listings = listings
    }

    /// Stamp this engine's account onto records the mapper built without one.
    ///
    /// GRE-511 fix round 1: this is NOT dead code, and calling it a no-op safety net was wrong. Every
    /// current `MessageMapper.label` call already passes `accountId`, but `reconcileLabels`'s
    /// EXISTING-label branch rebuilds a fresh `Label` from the mapper's output to keep the stored
    /// colour, and that rebuild forgot `accountId` and silently took `Label.init`'s default
    /// (`Account.migratedID`) until this same fix round added it explicitly there too. This call is
    /// what actually caught that bug before it reached the store. It stays as defence in depth: any
    /// future rebuild of a `Label` that forgets `accountId` the same way is still corrected here
    /// rather than silently claiming the wrong account. Do not remove it.
    private func owned(_ labels: [Label]) -> [Label] {
        labels.map { var l = $0; l.accountId = accountId; return l }
    }

    /// Chunk of message IDs fetched+ingested per progress tick. Kept modest so progress advances
    /// visibly and memory stays bounded on a large mailbox (`messagesMetadata` batches internally).
    private let fullSyncChunk = 200

    /// Progressive sync (2026-09-25): how many of the newest messages Phase 1 fetches before the
    /// mailbox opens. A count, not a number of days, because days are unbounded on a heavy mailbox.
    ///
    /// 250 since 2026-11-10 (founder): 2,000 kept a new tester on "Syncing your mailbox" for about 6
    /// minutes (the mini, after GRE-584's pacing; Gmail also throttles part of each batch at that
    /// rate). The backfill fetches what is missing newest first, so the rest of the newest mail
    /// follows within minutes, while the mailbox is already open.
    public static let initialSyncCount = 250
    /// Past this many changed or added messages in one delta, the delta does not fetch them: it takes
    /// the `historyTooOld` route instead (review 1-sync-store #2). Fetching is all or nothing and paced
    /// at about 28 messages a second, so 20,000 changed elsewhere held the account's sync for about
    /// 12 minutes, and one failure in that run started it over on the next tick. Listing each label
    /// costs a few pages instead. 1,000 is about 36 s of fetching.
    public static let largeDeltaThreshold = 1_000
    /// How many user labels' colors Phase 1 fetches at once (review 1-sync-store #6): one at a time,
    /// 300 labels were 300 round trips before any mail. Kept well under a metadata batch's 10, as
    /// Gmail refuses a user with too many requests in flight (`SyncTraffic`).
    public static let labelColorWidth = 4
    /// The gap between two backfill steps while Gmail is not pushing back.
    ///
    /// GRE-584: this was once the whole of the pacing ("about 1,500 messages a minute, half of Gmail's
    /// per-user quota"), which is right on AVERAGE, but a chunk's five requests went out back to back,
    /// ~1,000 units in a couple of seconds against ~250 per second. The sync log did show the 403
    /// rateLimitExceeded this comment predicted, every 5 to 20 minutes of a first backfill, and the
    /// new-mail check sharing the quota failed with it (live, Mac mini, 2026-11-09).
    ///
    /// 1.4 s since 2026-11-10 (founder, option B): at about one batch a second the new-mail check was
    /// still refused about once a minute on the mini; this halves the rate, one batch about every 2 s.
    /// A 135k-message mailbox then takes roughly 6 to 8 hours to download; the newest mail is there in
    /// the first minutes regardless (Phase 1).
    public static let backfillPace: Duration = .milliseconds(1400)
    /// Messages per backfill step: ONE batch request (`GmailBatch.requestSize`), so a new-mail check
    /// waits for at most one request in flight (`SyncTraffic`). 10 every 0.4 s is the same rate as the
    /// 200 every 8 s it replaced.
    public static let backfillStep = GmailBatch.requestSize
    /// The longest gap the backfill backs off to when Gmail keeps pushing back.
    public static let backfillMaxPace: Duration = .seconds(60)

    /// After Gmail pushed back: twice the gap (at least twice the pace), never past `backfillMaxPace`.
    static func slower(_ gap: Duration, pace: Duration) -> Duration {
        min(max(gap * 2, pace * 2), backfillMaxPace)
    }

    /// After a clean step: halfway back toward the pace.
    static func faster(_ gap: Duration, pace: Duration) -> Duration {
        max(gap / 2, pace)
    }

    /// Phase 1. The watermark is taken BEFORE listing, so anything that changes afterwards is the
    /// delta's job. Ids come back newest first (verified live, Task 0 of the plan). Anything Gmail
    /// does not serve here is simply not stored yet; the backfill finds it.
    public func initialSync(count: Int = SyncEngine.initialSyncCount,
                            onProgress: (@Sendable (_ done: Int, _ total: Int) -> Void)? = nil) async throws {
        let watermark = try await api.profileHistoryId()
        try await store.upsertLabels(owned(try await labelsWithColors()))
        let ids = try await api.listNewestMessageIDs(limit: count)
        onProgress?(0, ids.count)
        var done = 0
        for start in stride(from: 0, to: ids.count, by: fullSyncChunk) {
            let chunk = Array(ids[start..<min(start + fullSyncChunk, ids.count)])
            try await ingest(try await api.messagesMetadata(ids: chunk).messages)
            done += chunk.count
            onProgress?(done, ids.count)
        }
        try await store.setHistoryId(watermark, accountId: accountId)
        // Phase 1 fetched at most `count`, so the rest is owed. Also what re-opens the backfill after
        // a `historyTooOld` fallback, which is the one other caller. A reopen, not a bare clear, so a
        // pass already running cannot stamp over it (FR-I2).
        try await store.reopenBackfill(accountId: accountId)
    }

    /// Phase 2, one pass: every id Gmail lists, minus every id already stored, fetched newest first
    /// and paced. After `historyTooOld` the pass first RECONCILES stored mail's labels (FR-I3, reworked
    /// 2026-12-10): it lists each label's messages and sets every stored message's membership to match,
    /// so stored mail catches up with changes the delta never saw, without fetching it again.
    ///
    /// `onUpdating` says which kind of work the progress counts: true while the labels are reconciled
    /// (the sidebar's "Updating mail"), false once the pass is fetching what is missing.
    ///
    /// Stateless, so a quit or crash resumes without a saved position; an id that failed is still
    /// missing next pass; an id deleted in Gmail is simply no longer listed.
    public func backfillPass(pace: Duration = SyncEngine.backfillPace,
                             sleep: @escaping @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) },
                             onProgress: (@Sendable (_ done: Int, _ total: Int) -> Void)? = nil,
                             onUpdating: (@Sendable (_ updating: Bool) -> Void)? = nil) async throws -> BackfillOutcome {
        let state = try await store.syncState(accountId: accountId)
        let refresh = state?.backfillRefresh ?? false
        // A recent listing is reused, except by a refresh, which exists to see the mailbox as it is now.
        // `passStart` is when the listing STARTED, reused or not: a reopen at or after it may concern a
        // message the listing does not contain, so it blocks this pass's stamp (FR-I2).
        let listing: BackfillListings.Listing
        // Never one taken before a reopen (correctness review M1, 2026-11-11): the reopen is for a message
        // that listing does not hold, so a pass using it could never be stamped complete.
        if !refresh, let recent = await listings?.recent(accountId),
           state?.backfillReopenedAt.map({ $0 < recent.listedAt }) ?? true {
            listing = recent
        } else {
            let startedAt = Date()
            // Every page in the backfill's lane, one at a time (`SyncTraffic.backfillAccount`).
            let ids = try await SyncTraffic.$backfillAccount.withValue(accountId) { try await api.listAllMessageIDs() }
            listing = BackfillListings.Listing(ids: ids, listedAt: startedAt)
            await listings?.keep(listing, for: accountId)
        }
        let passStart = listing.listedAt
        let listed = listing.ids
        if refresh {
            // Before the fetch below, and before `stored` is read: a reconciliation adds no messages.
            // A listing or a store write that fails throws out of the pass with the flag still set, so
            // the next pass reconciles again; each label applied before it stays applied (each listing
            // is that label's complete set). `finishRefreshSweep` keeps the flag when a refresh was
            // requested after this pass listed (a second `historyTooOld` meanwhile).
            onUpdating?(true)
            try await reconcileLabelMembership(scope: listed, onProgress: onProgress)
            try await store.finishRefreshSweep(accountId: accountId, passStartedAt: passStart)
            onUpdating?(false)
        }
        let stored = Set(try await store.allMessageIDs(accountId: accountId))
        // `missing` is what this pass fetches, after a reconciliation too: mail that arrived while the
        // history was lost and that Phase 1's newest 250 did not reach.
        let missing = listed.filter { !stored.contains($0) }
        let total = listed.count
        var done = total - missing.count
        onProgress?(done, total)
        var accounted = 0
        var refusedChunks = 0
        // GRE-584: the gap before the next chunk. It doubles when Gmail pushes back (a chunk comes
        // back short, or is refused) and halves back toward `pace` after a clean one.
        var gap = pace
        for (index, start) in stride(from: 0, to: missing.count, by: Self.backfillStep).enumerated() {
            if index > 0 { await sleep(gap) }
            try Task.checkCancellation()
            let chunk = Array(missing[start..<min(start + Self.backfillStep, missing.count)])
            let batch: MetadataBatch
            do {
                // In the backfill's lane: each request waits while anything else for this account runs
                // or waits (`SyncTraffic.request`, applied by the client).
                batch = try await SyncTraffic.$backfillAccount.withValue(accountId) {
                    try await api.messagesMetadata(ids: chunk)
                }
            } catch let error as GmailError where error.isRetryable {
                // Refused even after the client's own retries: slow down and go on. These ids stay
                // missing, so the pass ends incomplete and the next pass fetches them. Ending the pass
                // here instead would re-list the whole mailbox to resume.
                gap = Self.slower(gap, pace: pace)
                refusedChunks += 1
                continue
            }
            gap = batch.missingIDs.isEmpty ? Self.faster(gap, pace: pace) : Self.slower(gap, pace: pace)
            try await ingest(batch.messages)
            // A gone id is accounted for, not owed: Gmail deleted it after the listing above, so it
            // drops out of the next listing on its own. Counting it as still missing would keep the
            // stamp off for a message that no longer exists, and re-list the mailbox for it.
            accounted += batch.messages.count + batch.goneIDs.count
            done += batch.messages.count + batch.goneIDs.count
            onProgress?(done, total)
        }
        guard accounted == missing.count else { return .incomplete(fetched: accounted, refused: refusedChunks) }
        // Conditional: a pass runs for up to an hour, and a delta that could not fetch a NEW message
        // meanwhile reopened the backfill. Stamping over that would retire the account with the new
        // message never fetched. Not stamped means the loop runs another pass, which lists again.
        guard try await store.stampBackfillCompleted(accountId: accountId, passStartedAt: passStart) else {
            // Refused for a reopen after this listing: the next pass lists again.
            await listings?.forget(accountId)
            return .incomplete(fetched: accounted, refused: refusedChunks)
        }
        await listings?.forget(accountId)
        return .complete
    }

    /// The developer CLI's "sync everything now": Phase 1, then unpaced backfill passes. At most five,
    /// so an id Gmail never serves cannot loop a hand-run command forever. The app never calls this.
    public func fullSync(onProgress: (@Sendable (_ done: Int, _ total: Int) -> Void)? = nil) async throws {
        try await initialSync(onProgress: onProgress)
        for _ in 0..<5 {
            if try await backfillPass(pace: .zero, sleep: { _ in }, onProgress: onProgress) == .complete { return }
        }
    }

    /// The `perf` log, where the sync's other lines are (`sync asleep=`, the list timings): `.notice`,
    /// so the lines are kept on disk. Never an id, an address or a history id.
    static let log = Logger(subsystem: "com.greenwichsteps.farnsworth", category: "perf")

    /// When each account's last `history.list` succeeded in this process, so a `historyTooOld` can say
    /// whether Gmail dropped fresh history (seconds) or the app had been away (no check this launch).
    private static let lastHistoryCheck = Mutex<[String: Date]>([:])

    /// The line logged when Gmail drops an account's history. `cursorMovedAgo` is how long since the
    /// cursor last advanced (`SyncState.lastDeltaAt`), `lastCheckAgo` how long since the last
    /// successful check in this process; nil is said as such.
    static func historyGoneLine(cursorMovedAgo: TimeInterval?, lastCheckAgo: TimeInterval?) -> String {
        func ago(_ t: TimeInterval?, _ none: String) -> String { t.map { "\(Int($0.rounded()))s" } ?? none }
        return "history gone cursorMoved=\(ago(cursorMovedAgo, "unknown")) lastCheck=\(ago(lastCheckAgo, "none-this-launch"))"
    }

    /// The line logged when a reconciliation finishes.
    static func reconcileLine(labels: Int, listed: Int, change: LabelMembershipChange, elapsed: Duration) -> String {
        let ms = elapsed.components.seconds * 1000 + elapsed.components.attoseconds / 1_000_000_000_000_000
        return "history gone reconcile labels=\(labels) listed=\(listed) added=\(change.added) "
            + "removed=\(change.removed) skipped=\(change.skipped) ms=\(ms)"
    }

    /// Gmail answered a label listing with nothing to trust (no INBOX); the pass ends and the next retries.
    struct LabelListingIncomplete: Error {}

    /// FR-I3, reworked 2026-12-10. After `historyTooOld`, bring every stored message's labels in line
    /// with Gmail by LISTING each label's messages (`messages.list?labelIds=`, Spam and Trash included)
    /// and setting membership to match (`MailStore.reconcileLabelMembership`), instead of re-fetching
    /// every message. On a 136k-message mailbox that is a few hundred list pages, against about 1,360
    /// batch requests and 680,000 quota units for the re-fetch, which took about 8 hours at its pace.
    ///
    /// Order: the label table first, so a label made at Gmail while the history was lost exists here;
    /// then each label Gmail has and this store tracks, listed and applied one at a time, each in the
    /// backfill's lane (one request at a time, yielding to opening mail and the new-mail check, with the
    /// lane's own spacing, about 4 pages a second at most: 20 of Gmail's 250 quota units a second).
    ///
    /// The cursor Phase 1 committed was taken BEFORE any of these listings (`initialSync` reads it
    /// first), so a change made during them is replayed by the next delta; one a delta already applied
    /// between a listing and its application is protected by the store's journal.
    private func reconcileLabelMembership(scope: [String],
                                          onProgress: (@Sendable (_ done: Int, _ total: Int) -> Void)?) async throws {
        let started = ContinuousClock.now
        let remote = try await SyncTraffic.$backfillAccount.withValue(accountId) { try await reconcileLabels() }
        guard !remote.isEmpty else { throw LabelListingIncomplete() }
        // Only labels Gmail has: a system label this store kept that Gmail no longer reports would make
        // every listing of it fail, and every pass with it.
        let labels = try await store.labelIDs(accountId: accountId).intersection(remote).sorted()
        // Progress weighted by how many stored messages carry each label, so the big ones move the bar
        // in proportion rather than each label counting the same (+1 so an empty label still counts).
        let counts = try await store.labelMembershipCounts(accountId: accountId)
        let weight = { (label: String) in (counts[label] ?? 0) + 1 }
        let total = labels.reduce(0) { $0 + weight($1) }
        var done = 0
        onProgress?(done, total)
        let scopeSet = Set(scope)
        var change = LabelMembershipChange()
        var listedCount = 0
        store.startLabelJournal(accountId: accountId)
        defer { store.stopLabelJournal(accountId: accountId) }
        for label in labels {
            try Task.checkCancellation()
            let since = Date()
            let ids = try await SyncTraffic.$backfillAccount.withValue(accountId) {
                try await api.listMessageIDs(labelId: label, includeSpamTrash: true)
            }
            let one = try await store.reconcileLabelMembership(labelId: label, listed: Set(ids), scope: scopeSet,
                                                                listedSince: since, accountId: accountId)
            change.added += one.added; change.removed += one.removed; change.skipped += one.skipped
            listedCount += ids.count
            done += weight(label)
            onProgress?(done, total)
        }
        let line = Self.reconcileLine(labels: labels.count, listed: listedCount, change: change,
                                      elapsed: ContinuousClock.now - started)
        Self.log.notice("\(line, privacy: .public)")
    }

    /// Labels for the local store. `users.labels.list` omits `color`, so each USER label is enriched
    /// with its full resource (`getLabel`) to pick up its color; system labels never carry a color and
    /// are taken from the list result as-is (no per-label fetch). Phase 1 only (`initialSync`), so a
    /// color change mid-session surfaces on the next Phase 1, which is acceptable (colors rarely
    /// change).
    private func labelsWithColors() async throws -> [Label] {
        let listed = try await api.listLabels()
        let users = listed.indices.filter { listed[$0].type == "user" }
        let api = self.api
        var full: [Int: GmailLabel] = [:]
        // `labelColorWidth` at a time, in list order.
        for start in stride(from: 0, to: users.count, by: Self.labelColorWidth) {
            let wave = users[start..<min(start + Self.labelColorWidth, users.count)]
            await withTaskGroup(of: (Int, GmailLabel?).self) { group in
                for i in wave {
                    let id = listed[i].id
                    // Color is cosmetic. A transient getLabel failure must NOT abort the whole Phase 1
                    // (which would also block message ingest, since labels sync first): fall back to the
                    // list entry (name + visibility, no color). Best-effort enrichment, never a gate.
                    group.addTask { (i, try? await api.getLabel(id: id)) }
                }
                for await (i, label) in group { if let label { full[i] = label } }
            }
        }
        return listed.indices.map { MessageMapper.label(full[$0] ?? listed[$0], accountId: accountId) }
    }

    /// Bring the local label table into line with Gmail's, EXCEPT for the colour of a label that
    /// already exists (GRE-485).
    ///
    /// That exception is not an oversight and is worth stating: `labels.list` omits colour, so the
    /// only way to notice a colour CHANGED in Gmail is a `getLabel` per user label per reconcile,
    /// which is the per-tick cost this method exists to avoid. A colour change therefore still waits
    /// for a Phase 1, as it did before. So does a label adopted while a transient `getLabel`
    /// failed, which stays colourless: pre-existing, inherited from `adoptUnknownLabels`.
    ///
    /// `incrementalDelta` never lists labels: it reduces history into message ids and ingests those.
    /// So labels reached the store by exactly two routes, and neither covers the ordinary case.
    /// Phase 1 runs on first launch or a dead watermark. `adoptUnknownLabels` fires only when an
    /// ingested message CARRIES an unknown id, so a brand-new EMPTY label was invisible indefinitely:
    /// you made it in Gmail web, came to file mail into it, and it was not there, with nothing to
    /// click. ⇧⌘N is called Synchronize Accounts and ran the one path that skipped labels.
    ///
    /// Deliberately NOT called from the background tick, which runs every 15s while focused. Labels
    /// change maybe weekly. Launch and the explicit sync are where it belongs, and every caller of
    /// `syncNow` now states which it is rather than inheriting a default.
    ///
    /// Costs ONE api call in the steady state. Colour enrichment (`getLabel`, GRE-217) touches only
    /// genuinely new labels, exactly as `adoptUnknownLabels` does.
    ///
    /// This is a SECOND WRITER against the label table. `ingest` used to read a `known` snapshot and
    /// write `message_label` rows in separate transactions, so a delete here could land between them
    /// and leave messages committed with no labels (GRE-437's failure mode, inferred, never
    /// reproduced). Since FR-I1 the read and the write share ONE transaction in
    /// `MailStore.ingestSynced`, and SQLite's single writer serializes this delete against it.
    /// Returns the ids Gmail listed, or none when the listing looked wrong (no INBOX) and was ignored.
    @discardableResult
    public func reconcileLabels() async throws -> Set<String> {
        let remote = try await api.listLabels()
        // The destructive direction needs a floor. Gmail ALWAYS returns INBOX, so a list without it
        // means the call came back wrong rather than the mailbox having no labels, and acting on it
        // would delete label rows. `message_label.labelId` cascades, so that takes every affected
        // message's associations with it: at the limit the entire mailbox reads as unfiled.
        //
        // INBOX rather than merely non-empty, because it also rejects a response that decoded into
        // something structurally wrong. No path is KNOWN to produce a short list (`listLabels` is one
        // un-paginated call that throws on any status >= 400), so this is hardening, not a patch.
        guard remote.contains(where: { $0.id == "INBOX" }) else { return [] }

        // `allLabels` is destructive by CONSEQUENCE at this call site, not by anything it does
        // itself: the loop below deletes every local user label absent from `remote`, so `local` must
        // hold exactly this account's labels. Widening `[accountId]` to more than one account here
        // would delete another account's labels and cascade away their message associations --
        // GRE-485's "confidently wrong data" shape, one account over. `allLabels`'s own doc used to
        // carry this warning when it took a single defaulted account; it lost the wording when the
        // parameter became a `Set`, so it is restated here, at the one call site it actually guards.
        let local = try await store.allLabels(accounts: [accountId])
        // `uniquingKeysWith`, not `uniqueKeysWithValues`: a duplicate id on the wire would be a
        // hard crash inside a sync rather than a sync that fails.
        let remoteByID = Dictionary(remote.map { ($0.id, $0) }, uniquingKeysWith: { $1 })

        // Gone from Gmail. The cascade removes the associations too, which is what Gmail itself did.
        // Until now a deleted label lingered in the sidebar AND stayed offered as a Move to
        // destination whose id Gmail no longer has, so using it would fail on the wire.
        //
        // USER labels only, and this is a safety floor rather than a rule about what Gmail does. A
        // system label is not something the user can delete, so absence from one response is much
        // more likely to mean the response was short than that the label is gone, and acting on it
        // is unrecoverable in a way the additive half is not: `message_label.labelId` cascades, so
        // dropping the five `CATEGORY_*` rows would erase every message's category AND break
        // `recategorize`, whose target must exist locally to satisfy the FK.
        //
        // The risk is NOT live on this account, and the deduction is worth writing down rather than
        // repeating: both writers into `label` go through `api.listLabels()` (`labelsWithColors` and
        // `adoptUnknownLabels`), so a system label present in the store can only have come from that
        // call, and the founder's store holds all five categories. `users.labels.list` therefore does
        // return them, whatever any other Gmail client's API wrapper chooses to show.
        for label in local where label.type == "user" && remoteByID[label.id] == nil {
            try await store.deleteLabel(id: label.id, accountId: accountId)
        }

        var updated: [Label] = []
        let localByID = Dictionary(local.map { ($0.id, $0) }, uniquingKeysWith: { $1 })
        for gl in remote {
            guard let existing = localByID[gl.id] else {
                // New: enrich colour, best-effort, never a gate (the `labelsWithColors` rule).
                let full = gl.type == "user" ? ((try? await api.getLabel(id: gl.id)) ?? gl) : gl
                updated.append(MessageMapper.label(full, accountId: accountId))
                continue
            }
            // Existing: take the name and visibility, KEEP the stored colour. `labels.list` omits
            // colour (get-only, live-confirmed in GRE-217), so upserting its result verbatim would
            // blank every colour `fullSync` enriched. This is also what makes a RENAME in Gmail show
            // up, which until now needed a full sync.
            let refreshed = MessageMapper.label(gl, accountId: accountId)
            updated.append(Label(id: refreshed.id, name: refreshed.name, type: refreshed.type,
                                 textColor: existing.textColor, bgColor: existing.bgColor,
                                 messageListVisibility: refreshed.messageListVisibility,
                                 labelListVisibility: refreshed.labelListVisibility,
                                 accountId: accountId))
        }
        try await store.upsertLabels(owned(updated))
        return Set(remote.map(\.id))
    }

    /// The new-mail check, ahead of the backfill (GRE-584): it waits only for the backfill request in
    /// flight, and the backfill starts no other while it waits or runs.
    public func incrementalDelta() async throws {
        await traffic.enterForeground(accountId)
        do {
            try await incrementalDeltaInLane()
            await traffic.leaveForeground(accountId)
        } catch {
            await traffic.leaveForeground(accountId)
            throw error
        }
    }

    private func incrementalDeltaInLane() async throws {
        guard let state = try await store.syncState(accountId: accountId), let hid = state.historyId else {
            try await initialSync(); return
        }
        // Before anything is read: a queued change that leaves the queue from here on may be newer
        // than what this delta fetches (`FlushJournal`).
        let started = Date()
        let records: [GmailHistoryRecord]
        let newID: String?
        do {
            (records, newID) = try await api.history(startHistoryId: hid)
            Self.lastHistoryCheck.withLock { $0[accountId] = Date() }
        } catch GmailError.historyTooOld {
            // Said before anything else, so a repeat can be told apart: Gmail dropping fresh history
            // (the cursor moved minutes ago, the last check a minute ago, as on 2026-12-10) or the
            // app having been away (no check this launch, the cursor days old).
            let now = Date()
            let lastCheck = Self.lastHistoryCheck.withLock { $0[accountId] }
            let line = Self.historyGoneLine(cursorMovedAgo: state.lastDeltaAt.map { now.timeIntervalSince($0) },
                                            lastCheckAgo: lastCheck.map { now.timeIntervalSince($0) })
            Self.log.notice("\(line, privacy: .public)")
            // Watermark too old -> Phase 1, not a whole mailbox sync. Phase 1 refreshes only the
            // newest 250, so older mail's labels are stale by however long we were away; the
            // backfill's next pass reconciles every label (FR-I3, `reconcileLabelMembership`). ONLY
            // here: a first sync has no stored mail to refresh. Phase 1 reads its watermark BEFORE
            // listing, and the reconciliation lists after Phase 1 committed it, so anything that
            // changes during the reconciliation is in the history the next delta replays.
            //
            // Requested BEFORE Phase 1, not after. `initialSync` commits a fresh cursor as its LAST
            // step, and once that lands, `history.list` no longer sees a watermark old enough to throw
            // `historyTooOld` again, so a quit or crash between the two calls in the old order lost
            // the refresh request permanently, with nothing left to ask for it a second time. Requested
            // first, a Phase 1 that then fails leaves the stale cursor in place, so the next delta hits
            // `historyTooOld` again and re-requests it (harmless: a plain UPDATE, not additive).
            try await store.requestBackfillRefresh(accountId: accountId)
            try await initialSync()
            return
        }
        let (added, reducedDeleted, changed) = HistoryReducer.reduce(records)
        var deleted = reducedDeleted
        // Fetched again whatever the history says (review 1-sync-store #4): a message whose queued
        // change has since left the queue had its labels skipped while it was queued, and a change
        // that was a no-op in Gmail writes no history to bring it back (`FlushJournal`).
        let flushed = store.flushedMessageIDs(accountId: accountId).subtracting(deleted)
        let toIngest = added.union(changed).union(flushed)
        if toIngest.count > Self.largeDeltaThreshold {
            // Too many to fetch (see `largeDeltaThreshold`): the deletions the history names are applied
            // here, as they cost nothing to fetch and the reconciliation keeps unlisted stored mail; the
            // rest goes the `historyTooOld` way, refresh requested first for the same reason as there.
            Self.log.notice("large delta changed=\(toIngest.count, privacy: .public) reconciling instead")
            if !deleted.isEmpty { try await store.deleteMessages(ids: Array(deleted), accountId: accountId) }
            try await store.requestBackfillRefresh(accountId: accountId)
            try await initialSync()
            store.forgetFlushed(accountId: accountId, notedBefore: started)   // the reconciliation covers them
            return
        }
        if !toIngest.isEmpty {
            let batch = try await api.messagesMetadata(ids: Array(toIngest))
            // A change sent while the fetch was in flight is newer than what it fetched (review
            // 1-sync-store #5): those messages keep their labels, and the next delta fetches them.
            try await ingest(batch.messages, heldIfFlushedSince: started)
            // Gmail answered 404: deleted after this history was written, typically draft autosave
            // churn or a send. That IS a deletion, whether or not the matching `messageDeleted` has
            // reached this batch of history yet, so it goes with the deletions below and never
            // reopens the backfill.
            deleted.formUnion(batch.goneIDs)
            if !batch.missingIDs.isEmpty {
                // NOT a throw: an id Gmail keeps listing but never serves would re-throw on every
                // delta and wedge this account for good (the reducer only drops a deleted id when the
                // deletion is in the same batch). The backfill re-lists the mailbox and fetches it.
                // A reopen rather than a bare clear: a pass running now listed before this message
                // existed, and must not stamp over it (FR-I2).
                //
                // A STORED one is different (review 1-sync-store #3): the backfill fetches only what
                // is listed and not stored, so it would never look at it, and the cursor below moves
                // past its change. Its labels are reconciled instead, as after `historyTooOld`; the
                // refresh request reopens the backfill too.
                if try await !store.storedMessageIDs(among: batch.missingIDs, accountId: accountId).isEmpty {
                    try await store.requestBackfillRefresh(accountId: accountId)
                } else {
                    try await store.reopenBackfill(accountId: accountId)
                }
            }
        }
        if !deleted.isEmpty {
            try await store.deleteMessages(ids: Array(deleted), accountId: accountId)
        }
        // Only when the cursor moved (overnight perf P5): an idle tick wrote the same id back every
        // 15 s per account, a write transaction for nothing.
        if let newID, newID != hid { try await store.setHistoryId(newID, accountId: accountId) }
        store.forgetFlushed(accountId: accountId, notedBefore: started)
    }

    public func verify() async throws -> (missing: Int, extra: Int) {
        let server = Set(try await api.listAllMessageIDs())
        let local = Set(try await store.allMessageIDs(accountId: accountId))
        return Reconciler.diff(local: local, server: server)
    }

    /// Pull specific messages into the store by id. Backs search (GRE-389): Gmail matches mail that was
    /// never synced, and a thread row cannot be built from a message that is not local
    /// (`message.threadId` is a NOT NULL FK to `thread(id)`), so the hits have to be ingested first.
    ///
    /// Delegates to the same private `ingest` the sync paths use, deliberately. That carries the
    /// authoritative label write AND the `pendingMutationMessageIDs` guard — a hand-rolled fetch-and-
    /// upsert here would silently drop the guard and let a search undo an un-flushed optimistic triage.
    /// Chunked like `initialSync` to bound memory and stay within batch limits.
    public func ingestMessages(ids: [String]) async throws {
        guard !ids.isEmpty else { return }
        for start in stride(from: 0, to: ids.count, by: fullSyncChunk) {
            let chunk = Array(ids[start..<min(start + fullSyncChunk, ids.count)])
            try await ingest(try await api.messagesMetadata(ids: chunk).messages)
        }
    }

    /// Gmail's answer for ONE message, ingested only when Gmail returned it (Open Draft, second
    /// security review): `.returned` after the store has Gmail's copy, `.gone` when Gmail says it was
    /// deleted, `.missing` when Gmail's answer left it out. Nothing is taken from the local tables.
    public enum SingleIngest: Sendable, Equatable { case returned, gone, missing }
    public func ingestExactly(id: String) async throws -> SingleIngest {
        let batch = try await api.messagesMetadata(ids: [id])
        if batch.goneIDs.contains(id) { return .gone }
        let metas = batch.messages.filter { $0.id == id }
        guard !metas.isEmpty, !batch.missingIDs.contains(id) else { return .missing }
        try await ingest(metas)
        return .returned
    }

    /// Pull whole any thread these messages introduced, so a search never leaves a partial one
    /// (GRE-433).
    ///
    /// Gmail matches MESSAGES, not threads, so pressing Enter can ingest one message of a
    /// twelve-message conversation. Nothing backfills the rest: `incrementalDelta` only moves forward.
    /// The row then shows a message count of 1 and the oldest LOCAL subject, the reading pane renders
    /// a truncated conversation with nothing saying so, and that thread joins All Mail in that state
    /// for good.
    ///
    /// Only threads the store had NEVER SEEN are fetched, which is what keeps this affordable: the
    /// issue's own estimate of one `threads.get` per hit, up to the 200 search cap, is not obviously
    /// acceptable. A thread the store already holds is complete once the account's backfill has
    /// finished (every listed message stored) and stays so through deltas, so it needs nothing. In a
    /// synced mailbox the normal cost is therefore ZERO extra calls. WHILE the backfill is still
    /// running a stored thread can be partial (Phase 1 took only its newest messages); this skips it
    /// anyway, and the backfill fills it in when it reaches the older ones.
    ///
    /// "Never seen" is decided by arithmetic rather than a second flag: for a thread the store did not
    /// have, the messages now in it are exactly the ones just ingested. The hits were server-ONLY by
    /// definition, so a pre-existing thread must hold something else besides them.
    public func completeThreadsNewlySeen(fromMessageIDs ids: [String]) async throws {
        guard !ids.isEmpty else { return }
        var ingestedPerThread: [String: Int] = [:]
        for id in ids {
            guard let m = try await store.message(id: id, accountId: accountId) else { continue }
            ingestedPerThread[m.threadId, default: 0] += 1
        }
        for (threadID, ingested) in ingestedPerThread {
            let local = try await store.messages(inThread: threadID, accountId: accountId)
            guard local.count == ingested else { continue }   // the store already held this thread
            let everything = try await api.threadMessageIDs(id: threadID)
            // No guard on an empty `missing`: `ingestMessages` returns on an empty list, so one here
            // is code nothing can break. A mutation confirmed it killed no test.
            let missing = Set(everything).subtracting(local.map(\.id))
            try await ingestMessages(ids: Array(missing))
        }
    }

    private func ingest(_ metas: [GmailMessageMeta], heldIfFlushedSince: Date? = nil) async throws {
        // `MessageMapper.message` stamps `accountId` onto the message, its thread AND every one of its
        // labels now (fix round 1 on GRE-205 Task 8), so nothing here needs a second pass re-stamping
        // just the message and thread the way it used to.
        let mapped = metas.map { MessageMapper.message($0, accountId: accountId) }
        let threads = mapped.map(\.thread)
        let messages = mapped.map(\.message)
        let allLabels = mapped.flatMap(\.labels)
        // Authoritative label write: replace each message's label set with the server's, EXCEPT for
        // messages with an un-flushed pending_mutation (the MutationFlusher owns those). This both
        // removes labels Gmail removed and avoids clobbering an optimistic in-app archive. The guard
        // itself is applied inside `ingestSynced`'s transaction; this read only decides which labels
        // are worth adopting, exactly the set the old three-step ingest adopted from.
        let pending = try await store.pendingMutationMessageIDs(accountId: accountId)
        let ids = Set(messages.map(\.id)).subtracting(pending)

        // GRE-437. `message_label.labelId` is a NOT NULL FK to `label(id)`, and before GRE-485 only a first
        // sync refreshed the label table, so a user label created in Gmail afterwards was unknown here and
        // the label write threw FK 787 for every message carrying it.
        //
        // Two steps, and both are needed. Adopting the label is what keeps the association, and matters
        // because the label table is otherwise refreshed only by Phase 1 and `reconcileLabels`: a label
        // merely DROPPED here would be dropped until one of those runs. Filtering (inside
        // `ingestSynced`) is the hard guarantee that survives adoption failing.
        //
        // Adoption needs the network, so it runs BEFORE the store write rather than inside it. It
        // only ever adds real Gmail labels, so an adoption that lands while the write then fails
        // leaves nothing wrong behind.
        try? await adoptUnknownLabels(in: allLabels.filter { ids.contains($0.messageId) })

        // ONE transaction (FR-I1). This was three, and a task stopped between them (window close,
        // sign-out, quit, or a `reconcileLabels` delete in the gap) left committed messages with no
        // labels that the backfill, for which stored means done, would never fetch again.
        try await store.ingestSynced(threads: threads, messages: messages, labels: allLabels,
                                     accountId: accountId, heldIfFlushedSince: heldIfFlushedSince)
    }

    /// Bring labels created in Gmail since the last full sync into the local table.
    ///
    /// Only the genuinely new ids are written. `labels.list` omits colour (it is get-only, live-confirmed
    /// in GRE-217), so upserting everything it returns would blank the colours `fullSync` enriched.
    /// The new ones are enriched individually, which is one extra call for what is normally one label.
    ///
    /// Costs NOTHING in the common case: no unknown ids means no API call at all. The caller treats a
    /// failure here as non-fatal, which degrades to dropping the association for this round rather than
    /// failing the ingest.
    private func adoptUnknownLabels(in labels: [MessageLabel]) async throws {
        let known = try await store.labelIDs(accountId: accountId)
        let unknown = Set(labels.map(\.labelId)).subtracting(known)
        guard !unknown.isEmpty else { return }

        let remote = try await api.listLabels().filter { unknown.contains($0.id) }
        guard !remote.isEmpty else { return }
        var adopted: [Label] = []
        for gl in remote {
            // Same best-effort enrichment as `labelsWithColors`: colour is cosmetic and must never gate
            // an ingest.
            let full = gl.type == "user" ? ((try? await api.getLabel(id: gl.id)) ?? gl) : gl
            adopted.append(MessageMapper.label(full, accountId: accountId))
        }
        try await store.upsertLabels(owned(adopted))
    }
}
