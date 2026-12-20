import XCTest
@testable import GmailSync
import GmailAPI
import MailStore
import GRDB

/// Progressive sync (2026-09-25). Every test syncs the SECOND account: every scoped read defaults to
/// the migrated one, so a fixture on the default account cannot see the account parameter at all.
final class ProgressiveSyncTests: XCTestCase {
    private let account = "second"

    private func store() async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertAccount(Account(id: account, email: "b@example.com", sortIndex: 1))
        return s
    }

    /// `n` messages, newest first (list order), in one thread each, all in the Inbox.
    private func api(_ n: Int) -> FakeGmailAPI {
        let a = FakeGmailAPI()
        a.historyId = "500"
        a.messages = (0..<n).map { i in
            GmailMessageMeta(id: "m\(i)", threadId: "t\(i)", labelIds: ["INBOX"], snippet: "s",
                             internalDate: String(2_000_000 - i), sizeEstimate: 1, payload: nil)
        }
        return a
    }

    private func engine(_ api: FakeGmailAPI, _ s: MailStore) -> SyncEngine {
        SyncEngine(api: api, store: s, accountId: account)
    }

    private let noSleep: @Sendable (Duration) async -> Void = { _ in }

    func testPhaseOneStoresExactlyTheNewestNAndWritesTheCursorAtTheWatermark() async throws {
        let s = try await store(); let a = api(10)
        try await engine(a, s).initialSync(count: 4)
        let ids = Set(try await s.allMessageIDs(accountId: account))
        XCTAssertEqual(ids, ["m0", "m1", "m2", "m3"])
        let state = try await s.syncState(accountId: account)
        XCTAssertEqual(state?.historyId, "500")
        XCTAssertNil(state?.backfillCompletedAt, "Phase 1 alone must leave the backfill owed")
    }

    /// Phase 1 asks Gmail for the newest `count` ids and no more, never the whole mailbox (GRE-536).
    func testPhaseOneListsOnlyTheNewestNNotTheWholeMailbox() async throws {
        let s = try await store(); let a = api(10)
        try await engine(a, s).initialSync(count: 4)
        XCTAssertEqual(a.listNewestLimits, [4])
        XCTAssertEqual(a.listAllCalls, 0, "the full listing is the backfill's, not Phase 1's")
    }

    func testABackfillPassFetchesTheRestAndStampsCompletion() async throws {
        let s = try await store(); let a = api(10)
        let e = engine(a, s)
        try await e.initialSync(count: 4)
        let outcome = try await e.backfillPass(pace: .zero, sleep: noSleep)
        XCTAssertEqual(outcome, .complete)
        let count = try await s.allMessageIDs(accountId: account).count
        XCTAssertEqual(count, 10)
        let state = try await s.syncState(accountId: account)
        XCTAssertNotNil(state?.backfillCompletedAt)
    }

    /// Asserted on what the fake was ASKED for, not on the final count: re-fetching everything also
    /// ends with ten messages stored, so a count cannot tell "resumed" from "started over".
    func testAnInterruptedBackfillFetchesOnlyWhatIsMissing() async throws {
        let s = try await store(); let a = api(10)
        let e = engine(a, s)
        try await e.initialSync(count: 6)
        let before = a.metadataRequests.count
        _ = try await e.backfillPass(pace: .zero, sleep: noSleep)
        let asked = Set(a.metadataRequests.dropFirst(before).flatMap { $0 })
        XCTAssertEqual(asked, ["m6", "m7", "m8", "m9"])
    }

    func testARateLimitedMessageIsReportedNotDroppedAndArrivesOnTheNextPass() async throws {
        let s = try await store(); let a = api(10)
        let e = engine(a, s)
        try await e.initialSync(count: 4)
        a.unfetchable = ["m8": 1]
        let first = try await e.backfillPass(pace: .zero, sleep: noSleep)
        XCTAssertEqual(first, .incomplete(fetched: 5))
        let afterFirst = try await s.syncState(accountId: account)
        XCTAssertNil(afterFirst?.backfillCompletedAt)
        let second = try await e.backfillPass(pace: .zero, sleep: noSleep)
        XCTAssertEqual(second, .complete)
        let ids = Set(try await s.allMessageIDs(accountId: account))
        XCTAssertTrue(ids.contains("m8"))
    }

    func testTheBackfillSleepsThePaceBetweenChunksButNotBeforeTheFirst() async throws {
        let s = try await store(); let a = api(4 + 25)   // Phase 1 takes 4; 25 missing = 3 steps of 10
        let e = engine(a, s)
        try await e.initialSync(count: 4)
        let slept = SleepLog()
        _ = try await e.backfillPass(pace: .seconds(8), sleep: { await slept.add($0) })
        let durations = await slept.all
        XCTAssertEqual(durations, [.seconds(8), .seconds(8)])
    }

    /// GRE-584: when Gmail pushes back (a step comes back with ids it would not serve), the gap before
    /// the next step doubles, and a clean step halves it again toward the pace. Otherwise the backfill
    /// kept bursting at Gmail's limit, and the new-mail check sharing that quota was refused with it.
    func testTheBackfillSlowsDownWhenGmailPushesBackAndRecovers() async throws {
        let s = try await store(); let a = api(4 + 40)   // Phase 1 takes 4; 40 missing = 4 steps of 10
        let e = engine(a, s)
        try await e.initialSync(count: 4)
        a.unfetchable = ["m10": 1]                        // the first step (m4...m13) comes back short
        let slept = SleepLog()
        _ = try await e.backfillPass(pace: .seconds(8), sleep: { await slept.add($0) })
        let durations = await slept.all
        XCTAssertEqual(durations, [.seconds(16), .seconds(8), .seconds(8)])
    }

    /// GRE-584: a step Gmail refuses outright (403 rateLimitExceeded, after the client's own retries)
    /// no longer ends the pass. The gap doubles, the pass goes on, and the refused ids are still
    /// missing, so the pass is incomplete and the next one fetches them.
    func testARefusedStepSlowsTheBackfillAndIsFetchedNextPass() async throws {
        let s = try await store(); let a = api(4 + 30)   // 3 steps of 10
        let e = engine(a, s)
        try await e.initialSync(count: 4)
        a.metadataErrors = [.http(status: 403, body: "rateLimitExceeded")]
        let slept = SleepLog()
        let first = try await e.backfillPass(pace: .seconds(8), sleep: { await slept.add($0) })
        XCTAssertEqual(first, .incomplete(fetched: 20, refused: 1))
        let durations = await slept.all
        XCTAssertEqual(durations, [.seconds(16), .seconds(8)])
        let second = try await e.backfillPass(pace: .zero, sleep: noSleep)
        XCTAssertEqual(second, .complete)
        let count = try await s.allMessageIDs(accountId: account).count
        XCTAssertEqual(count, 34)
    }

    /// The gap never grows past `backfillMaxPace`, however long Gmail keeps refusing.
    func testTheBackfillGapIsCapped() async throws {
        let s = try await store(); let a = api(4 + 80)   // 8 steps
        let e = engine(a, s)
        try await e.initialSync(count: 4)
        a.metadataErrors = Array(repeating: .http(status: 429, body: ""), count: 7)
        let slept = SleepLog()
        _ = try await e.backfillPass(pace: .seconds(8), sleep: { await slept.add($0) })
        let durations = await slept.all
        XCTAssertEqual(durations.last, SyncEngine.backfillMaxPace)
        XCTAssertTrue(durations.allSatisfy { $0 <= SyncEngine.backfillMaxPace })
    }

    /// A permanent error still ends the pass: only a slow-down signal is skipped past.
    func testAPermanentErrorStillEndsThePass() async throws {
        let s = try await store(); let a = api(4 + 450)
        let e = engine(a, s)
        try await e.initialSync(count: 4)
        a.metadataErrors = [.http(status: 401, body: "unauthorized")]
        do {
            _ = try await e.backfillPass(pace: .zero, sleep: noSleep)
            XCTFail("a 401 must end the pass")
        } catch let error as GmailError {
            guard case .http(401, _) = error else { return XCTFail("\(error)") }
        }
    }

    /// The delta's half of never dropping mail: an id it could not fetch hands the account back to
    /// the backfill rather than wedging the cursor (see the plan's deviation note).
    func testADeltaThatCannotFetchAMessageAdvancesAndReopensTheBackfill() async throws {
        let s = try await store(); let a = api(3)
        let e = engine(a, s)
        try await e.initialSync(count: 3)
        try await s.setBackfillCompleted(accountId: account, at: Date())
        a.messages.insert(GmailMessageMeta(id: "new", threadId: "tn", labelIds: ["INBOX"], snippet: "s",
                                           internalDate: "3000000", sizeEstimate: 1, payload: nil), at: 0)
        a.historyRecords = [GmailHistoryRecord(messagesAdded: [.init(message: .init(id: "new"))])]
        a.newHistoryId = "600"
        a.unfetchable = ["new": Int.max]
        try await e.incrementalDelta()
        let state = try await s.syncState(accountId: account)
        XCTAssertEqual(state?.historyId, "600", "the cursor must advance, or one bad id wedges every delta")
        XCTAssertNil(state?.backfillCompletedAt, "the missing message must be handed to the backfill")
    }

    func testHistoryTooOldRunsPhaseOneNotAWholeMailboxSync() async throws {
        let s = try await store(); let a = api(3000)
        let e = engine(a, s)
        try await e.initialSync(count: 10)
        try await s.setBackfillCompleted(accountId: account, at: Date())
        a.throwHistoryTooOld = true
        let before = a.metadataRequests.count
        try await e.incrementalDelta()
        let fetched = a.metadataRequests.dropFirst(before).flatMap { $0 }.count
        XCTAssertEqual(fetched, SyncEngine.initialSyncCount)
        let state = try await s.syncState(accountId: account)
        XCTAssertNil(state?.backfillCompletedAt)
    }

    /// R1 (closing review). `initialSync` commits a fresh cursor as its LAST step, so once that lands
    /// no later delta can hit `historyTooOld` again to ask a second time. A quit or crash between
    /// "commit the cursor" and "request the refresh" would lose the request permanently. Requesting
    /// FIRST means a Phase 1 that then fails leaves the stale cursor in place, so the request already
    /// landed. Simulated by making Phase 1 itself fail on its very first network call
    /// (`listLabelsError`, inside `labelsWithColors`): if the refresh survives that, it was requested
    /// before Phase 1 ran, not after.
    func testHistoryTooOldRequestsTheRefreshBeforePhaseOneCanFail() async throws {
        let s = try await store()
        try await s.setHistoryId("1", accountId: account)
        let a = api(3)
        let e = engine(a, s)
        a.throwHistoryTooOld = true
        a.listLabelsError = .http(status: 500, body: "boom")
        do {
            try await e.incrementalDelta()
            XCTFail("Phase 1's failure must propagate, not be swallowed")
        } catch {}
        let state = try await s.syncState(accountId: account)
        XCTAssertEqual(state?.backfillRefresh, true,
                       "the refresh must be requested before Phase 1 runs, so a failed Phase 1 does not lose it")
    }

    /// FR-I1. The ingest's rows and their labels land in ONE transaction, so a failure at the label
    /// step leaves none of the batch behind. Before, threads and messages had already committed, so
    /// the messages sat in the store with no labels, and the backfill (for which stored means done)
    /// never fetched them again. The failure is real SQLite, a trigger aborting the label insert,
    /// not a mock of the store.
    func testAnIngestThatFailsAtTheLabelStepLeavesNoMessagesBehind() async throws {
        let queue = try DatabaseQueue()
        let s = try MailStore(queue)
        try await s.upsertAccount(Account(id: account, email: "b@example.com", sortIndex: 1))
        try await queue.write { db in
            try db.execute(sql: """
                CREATE TRIGGER inject_label_failure BEFORE INSERT ON message_label
                BEGIN SELECT RAISE(ABORT, 'injected label failure'); END
                """)
        }
        let a = api(3)
        do {
            try await engine(a, s).ingestMessages(ids: ["m0", "m1", "m2"])
            XCTFail("the injected label failure must surface")
        } catch {}
        let ids = try await s.allMessageIDs(accountId: account)
        XCTAssertEqual(ids, [], "no message of the failed batch may be stored without its labels")
        let thread = try await s.thread(id: "t0", accountId: account)
        XCTAssertNil(thread)
    }

    /// Cancellation (window close, sign-out, quit) between chunks stops the pass BEFORE it asks
    /// Gmail for the next chunk, rather than spending quota on a fetch nothing will store.
    func testCancellingTheBackfillStopsBeforeTheNextChunk() async throws {
        let s = try await store(); let a = api(4 + 450)
        let e = engine(a, s)
        try await e.initialSync(count: 4)
        let before = a.metadataRequests.count
        let pass = Task {
            try await e.backfillPass(pace: .seconds(8), sleep: { _ in
                withUnsafeCurrentTask { $0?.cancel() }
            })
        }
        do {
            _ = try await pass.value
            XCTFail("a cancelled pass must throw")
        } catch is CancellationError {
        } catch {
            XCTFail("expected CancellationError, got \(error)")
        }
        XCTAssertEqual(a.metadataRequests.count - before, 1, "only the first chunk may be requested")
    }

    /// FR-I2. A pass lists at its start and runs for up to an hour. A delta that meanwhile cannot
    /// fetch a NEW message reopens the backfill; the pass then finishes its OLD listing, and it must
    /// NOT stamp complete, or the new message is never fetched. The next pass lists again and gets
    /// it. Synced on the second account while the first holds a finished backfill, which must stay
    /// exactly as it was.
    func testAReopenDuringAPassKeepsTheStampOffAndTheNextPassFetchesTheNewMessage() async throws {
        let s = try await store()
        try await s.setHistoryId("1", accountId: Account.migratedID)
        let primaryStamp = Date(timeIntervalSince1970: 1_000_000)
        try await s.setBackfillCompleted(accountId: Account.migratedID, at: primaryStamp)
        let a = api(4 + 20)   // Phase 1 takes 4; 20 missing = 2 steps, so exactly one sleep
        let e = engine(a, s)
        try await e.initialSync(count: 4)
        let newMessage = GmailMessageMeta(id: "new", threadId: "tn", labelIds: ["INBOX"], snippet: "s",
                                          internalDate: "3000000", sizeEstimate: 1, payload: nil)
        let first = try await e.backfillPass(pace: .seconds(8), sleep: { _ in
            // Between chunks, mail arrives and a delta cannot fetch it yet.
            a.messages.insert(newMessage, at: 0)
            a.historyRecords = [GmailHistoryRecord(messagesAdded: [.init(message: .init(id: "new"))])]
            a.newHistoryId = "600"
            a.unfetchable = ["new": 1]
            try? await e.incrementalDelta()
        })
        XCTAssertEqual(first, .incomplete(fetched: 20), "the pass must not stamp over a mid-pass reopen")
        let afterFirst = try await s.syncState(accountId: account)
        XCTAssertNil(afterFirst?.backfillCompletedAt)
        XCTAssertNotNil(afterFirst?.backfillReopenedAt)

        let second = try await e.backfillPass(pace: .zero, sleep: noSleep)
        XCTAssertEqual(second, .complete)
        let ids = Set(try await s.allMessageIDs(accountId: account))
        XCTAssertTrue(ids.contains("new"), "the next pass lists again and fetches the new message")
        let primary = try await s.syncState(accountId: Account.migratedID)
        XCTAssertEqual(primary?.backfillCompletedAt, primaryStamp, "the other account is untouched")
        XCTAssertNil(primary?.backfillReopenedAt)
    }

    /// FR-I3. After `historyTooOld` the delta has lost track of stored mail beyond the newest 2,000,
    /// which Phase 1 refreshes. A message archived in Gmail while we were away keeps INBOX locally
    /// until a refresh pass re-fetches it; an ordinary pass never would, since it skips stored ids.
    /// The refresh is cleared by the stamp, so the pass after it fetches only what is missing again.
    func testHistoryTooOldAsksTheBackfillToRefreshStoredMailAndOnlyOnce() async throws {
        let s = try await store()
        try await s.setHistoryId("1", accountId: Account.migratedID)
        let total = SyncEngine.initialSyncCount + 10
        let a = api(total)
        let e = engine(a, s)
        try await e.initialSync(count: total)
        let firstPass = try await e.backfillPass(pace: .zero, sleep: noSleep)
        XCTAssertEqual(firstPass, .complete)

        // Archived in Gmail while we were away; older than the newest 2,000.
        let old = total - 3
        a.messages[old] = GmailMessageMeta(id: "m\(old)", threadId: "t\(old)", labelIds: [], snippet: "s",
                                           internalDate: String(2_000_000 - old), sizeEstimate: 1, payload: nil)
        a.throwHistoryTooOld = true
        try await e.incrementalDelta()
        let stale = try await s.labelIDs(forMessage: "m\(old)", accountId: account)
        XCTAssertEqual(stale, ["INBOX"], "Phase 1 alone does not reach it")
        let requested = try await s.syncState(accountId: account)
        XCTAssertEqual(requested?.backfillRefresh, true)
        XCTAssertNil(requested?.backfillCompletedAt)

        let refreshPass = try await e.backfillPass(pace: .zero, sleep: noSleep)
        XCTAssertEqual(refreshPass, .complete)
        let corrected = try await s.labelIDs(forMessage: "m\(old)", accountId: account)
        XCTAssertEqual(corrected, [], "the refresh pass re-fetched stored mail and corrected its labels")
        let cleared = try await s.syncState(accountId: account)
        XCTAssertEqual(cleared?.backfillRefresh, false, "the stamp clears the refresh")
        XCTAssertNotNil(cleared?.backfillCompletedAt)

        // An ordinary reopen afterwards: a normal pass, which re-fetches nothing already stored.
        try await s.reopenBackfill(accountId: account)
        let before = a.metadataRequests.count
        let normalPass = try await e.backfillPass(pace: .zero, sleep: noSleep)
        XCTAssertEqual(normalPass, .complete)
        XCTAssertEqual(a.metadataRequests.count, before, "a normal pass must not refetch stored mail")

        let primary = try await s.syncState(accountId: Account.migratedID)
        XCTAssertEqual(primary?.backfillRefresh, false, "the refresh is scoped to its account")
    }

    /// Review 1-sync-store #2. A change made elsewhere to a huge number of messages (select all in
    /// Promotions, mark read) used to be fetched in ONE all-or-nothing metadata call: about 12 minutes
    /// for 20,000 at the client's pace, holding the account's sync for all of it, and a single failure
    /// in the run started all 12 minutes over on the next tick. Past `largeDeltaThreshold` stored
    /// changes the delta now takes the `historyTooOld` route: Phase 1, then the backfill lists each
    /// label and sets membership to match. Deletions are still applied straight from the history.
    func testAVeryLargeDeltaReconcilesByListingInsteadOfFetchingEveryMessage() async throws {
        let s = try await store()
        let total = SyncEngine.largeDeltaThreshold + 10
        let a = api(total)
        let e = engine(a, s)
        try await e.initialSync(count: total)
        let complete = try await e.backfillPass(pace: .zero, sleep: noSleep)
        XCTAssertEqual(complete, .complete)

        // Every message archived in Gmail web at once, and one deleted.
        for i in 0..<total {
            a.messages[i] = GmailMessageMeta(id: "m\(i)", threadId: "t\(i)", labelIds: [], snippet: "s",
                                             internalDate: String(2_000_000 - i), sizeEstimate: 1, payload: nil)
        }
        a.messages.removeAll { $0.id == "m5" }                    // deleted in Gmail too
        a.historyRecords = [GmailHistoryRecord(messagesDeleted: [.init(message: .init(id: "m5"))],
                                               labelsRemoved: (0..<total).map { .init(message: .init(id: "m\($0)")) })]
        a.historyId = "900"
        let before = a.metadataRequests.count

        try await e.incrementalDelta()

        let biggest = a.metadataRequests[before...].map(\.count).max() ?? 0
        XCTAssertLessThanOrEqual(biggest, SyncEngine.initialSyncCount,
                                 "the delta fetched every changed message in one run")
        let state = try await s.syncState(accountId: account)
        XCTAssertEqual(state?.backfillRefresh, true, "the backfill was not asked to reconcile the labels")
        XCTAssertEqual(state?.historyId, "900", "the cursor moved to Phase 1's watermark")
        let stored = try await s.allMessageIDs(accountId: account)
        XCTAssertFalse(stored.contains("m5"), "the deletion in the history was dropped")

        let refresh = try await e.backfillPass(pace: .zero, sleep: noSleep)
        XCTAssertEqual(refresh, .complete)
        let oldest = try await s.labelIDs(forMessage: "m\(total - 1)", accountId: account)
        XCTAssertEqual(oldest, [], "the reconciliation archived what Phase 1 did not reach")
    }

    /// Review 1-sync-store #3. A STORED message whose change the delta cannot fetch (its sub-request
    /// refused in every round) used to be handed to the backfill, which fetches only listed-minus-stored
    /// ids and so never looks at it again: the change was lost while the cursor moved past it. Such a
    /// message now asks the backfill to reconcile labels, which reaches stored mail without a fetch.
    func testAStoredMessageWhoseChangeCannotBeFetchedIsReconciledByTheBackfill() async throws {
        let s = try await store()
        let a = api(5)
        let e = engine(a, s)
        try await e.initialSync(count: 5)
        let complete = try await e.backfillPass(pace: .zero, sleep: noSleep)
        XCTAssertEqual(complete, .complete)

        // Archived on the phone; Gmail refuses its metadata for the whole delta.
        a.messages[3] = GmailMessageMeta(id: "m3", threadId: "t3", labelIds: [], snippet: "s",
                                         internalDate: String(2_000_000 - 3), sizeEstimate: 1, payload: nil)
        a.unfetchable["m3"] = 1
        a.historyRecords = [GmailHistoryRecord(labelsRemoved: [.init(message: .init(id: "m3"))])]
        try await e.incrementalDelta()

        let state = try await s.syncState(accountId: account)
        XCTAssertEqual(state?.backfillRefresh, true, "nothing will ever look at the stored message again")
        let pass = try await e.backfillPass(pace: .zero, sleep: noSleep)
        XCTAssertEqual(pass, .complete)
        let labels = try await s.labelIDs(forMessage: "m3", accountId: account)
        XCTAssertEqual(labels, [], "the archive made elsewhere was lost")
    }

    /// A NEW message Gmail would not serve still goes to an ordinary pass: nothing stored is stale, so
    /// no label reconciliation is owed.
    func testANewMessageThatCannotBeFetchedOnlyReopensTheBackfill() async throws {
        let s = try await store()
        let a = api(3)
        let e = engine(a, s)
        try await e.initialSync(count: 3)
        _ = try await e.backfillPass(pace: .zero, sleep: noSleep)
        a.messages.insert(GmailMessageMeta(id: "new", threadId: "tn", labelIds: ["INBOX"], snippet: "s",
                                           internalDate: "3000000", sizeEstimate: 1, payload: nil), at: 0)
        a.unfetchable["new"] = 1
        a.historyRecords = [GmailHistoryRecord(messagesAdded: [.init(message: .init(id: "new"))])]
        try await e.incrementalDelta()

        let state = try await s.syncState(accountId: account)
        XCTAssertEqual(state?.backfillRefresh, false)
        XCTAssertNil(state?.backfillCompletedAt, "reopened, so the next pass fetches it")
    }

    /// Only `historyTooOld` asks for a refresh; a first sync (no cursor) has nothing stored to refresh.
    func testAFirstSyncDoesNotAskForARefresh() async throws {
        let s = try await store(); let a = api(3)
        try await engine(a, s).incrementalDelta()   // no cursor: Phase 1
        let state = try await s.syncState(accountId: account)
        XCTAssertEqual(state?.backfillRefresh, false)
    }

    /// M1. An ordinary delta, one that fetched everything it was told about, writes only the cursor:
    /// the backfill stamp stays. A whole-row write of `sync_state` would clear it on every 15s tick
    /// and re-list the whole mailbox forever.
    func testAnOrdinaryDeltaKeepsTheBackfillStamp() async throws {
        let s = try await store(); let a = api(3)
        let e = engine(a, s)
        try await e.initialSync(count: 3)
        let pass = try await e.backfillPass(pace: .zero, sleep: noSleep)
        XCTAssertEqual(pass, .complete)
        let stamped = try await s.syncState(accountId: account)
        let stamp = try XCTUnwrap(stamped?.backfillCompletedAt)
        a.messages.insert(GmailMessageMeta(id: "new", threadId: "tn", labelIds: ["INBOX"], snippet: "s",
                                           internalDate: "3000000", sizeEstimate: 1, payload: nil), at: 0)
        a.historyRecords = [GmailHistoryRecord(messagesAdded: [.init(message: .init(id: "new"))])]
        a.newHistoryId = "600"
        try await e.incrementalDelta()
        let after = try await s.syncState(accountId: account)
        XCTAssertEqual(after?.historyId, "600")
        XCTAssertEqual(after?.backfillCompletedAt, stamp, "a delta with nothing missing must not reopen the backfill")
        let ids = Set(try await s.allMessageIDs(accountId: account))
        XCTAssertTrue(ids.contains("new"))
    }

    /// FR-I3 (reworked 2026-12-10, the refresh is a label reconciliation): the reconciliation ends the
    /// refresh, whatever the fetch after it does. With a message Gmail lists but never serves, the pass
    /// cannot complete, yet the flag is cleared and no stored mail is fetched again: the pass, and the
    /// one after it, ask only for what is unstored.
    func testARefreshEndsWithItsReconciliationEvenWhenAMessageIsNeverServed() async throws {
        let s = try await store(); let a = api(10)
        let e = engine(a, s)
        try await e.initialSync(count: 10)
        a.messages.insert(GmailMessageMeta(id: "x", threadId: "tx", labelIds: ["INBOX"], snippet: "s",
                                           internalDate: "3000000", sizeEstimate: 1, payload: nil), at: 0)
        a.unfetchable = ["x": Int.max]
        try await s.requestBackfillRefresh(accountId: account)
        let before = a.metadataRequests.count
        let refreshPass = try await e.backfillPass(pace: .zero, sleep: noSleep)
        XCTAssertEqual(refreshPass, .incomplete(fetched: 0))
        XCTAssertEqual(a.metadataRequests.dropFirst(before).flatMap { $0 }, ["x"],
                       "the refresh fetched no stored message, only the unstored one")
        let afterRefresh = try await s.syncState(accountId: account)
        XCTAssertEqual(afterRefresh?.backfillRefresh, false, "the reconciliation finished, so the refresh is over")
        XCTAssertNil(afterRefresh?.backfillCompletedAt, "x is still owed")

        let next = a.metadataRequests.count
        _ = try await e.backfillPass(pace: .zero, sleep: noSleep)
        let asked = a.metadataRequests.dropFirst(next).flatMap { $0 }
        XCTAssertEqual(asked, ["x"], "the next pass asks only for what is unstored")
    }

    /// R4 (closing review), kept for the reconciliation. `finishRefreshSweep` sits textually AFTER the
    /// reconciliation, so a pass whose reconciliation THROWS partway never reaches it and the flag must
    /// stay set: the next pass reconciles again rather than believing the refresh finished. Verified
    /// with a real SQLite failure (a trigger aborting the removal of one message's Inbox label), not a
    /// mock of the store, matching `testAnIngestThatFailsAtTheLabelStepLeavesNoMessagesBehind`.
    ///
    /// Mutation-check: moving the `finishRefreshSweep` call to BEFORE the reconciliation makes this
    /// test fail (the flag clears although the reconciliation threw).
    func testARefreshPassThatThrowsMidReconciliationLeavesTheFlagSet() async throws {
        let queue = try DatabaseQueue()
        let s = try MailStore(queue)
        try await s.upsertAccount(Account(id: account, email: "b@example.com", sortIndex: 1))
        let a = api(20)
        let e = engine(a, s)
        try await e.initialSync(count: 20)
        // Archived at Gmail while the history was lost: the reconciliation will remove its Inbox label.
        a.messages[12] = GmailMessageMeta(id: "m12", threadId: "t12", labelIds: [], snippet: "s",
                                          internalDate: String(2_000_000 - 12), sizeEstimate: 1, payload: nil)
        try await s.requestBackfillRefresh(accountId: account)
        try await queue.write { db in
            try db.execute(sql: """
                CREATE TRIGGER inject_reconcile_failure BEFORE DELETE ON message_label
                WHEN OLD.messageId = 'm12'
                BEGIN SELECT RAISE(ABORT, 'injected reconciliation failure'); END
                """)
        }
        do {
            _ = try await e.backfillPass(pace: .zero, sleep: noSleep)
            XCTFail("the injected failure must surface")
        } catch {}
        let state = try await s.syncState(accountId: account)
        XCTAssertEqual(state?.backfillRefresh, true,
                       "a pass that throws before finishing its reconciliation must not clear the flag")
    }

    /// FR-I3 amended: a refresh requested while a refresh pass runs was listed against by nobody, so
    /// that pass must not clear it. Since 2026-12-10 the pass reconciles the 4 stored messages' labels
    /// and then fetches the 250 it does not have; the request lands during that fetch.
    func testARefreshRequestedMidPassSurvivesThatPass() async throws {
        let s = try await store(); let a = api(4 + 250)
        let e = engine(a, s)
        try await e.initialSync(count: 4)
        try await s.requestBackfillRefresh(accountId: account)
        let pass = try await e.backfillPass(pace: .seconds(8), sleep: { _ in
            try? await s.requestBackfillRefresh(accountId: "second")
        })
        XCTAssertEqual(pass, .incomplete(fetched: 250))
        let state = try await s.syncState(accountId: account)
        XCTAssertEqual(state?.backfillRefresh, true, "a refresh requested after the pass started must survive it")
        XCTAssertNil(state?.backfillCompletedAt)
    }
}

actor SleepLog {
    private(set) var all: [Duration] = []
    func add(_ d: Duration) { all.append(d) }
}
