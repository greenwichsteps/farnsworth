import XCTest
@testable import GmailSync
import GmailAPI
import MailStore

/// After Gmail drops an account's history (`historyTooOld`), stored mail's labels are brought back in
/// line by listing each label's messages, not by re-fetching every message (founder, 2026-12-10: the
/// re-fetch was ~1,360 batch requests and about 8 hours on a 136k-message mailbox, after Gmail answered
/// 404 one minute after a successful sync).
///
/// Every test syncs the SECOND account (the house rule: a fixture on the default account cannot see
/// the account parameter), and a refresh is requested directly, which is the state the 404 leaves
/// behind for every message Phase 1's newest 250 did not reach.
final class LabelReconciliationTests: XCTestCase {
    private let account = "second"
    private let noSleep: @Sendable (Duration) async -> Void = { _ in }

    private func store() async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertAccount(Account(id: account, email: "b@example.com", sortIndex: 1))
        return s
    }

    private func meta(_ id: String, _ labels: [String], age: Int) -> GmailMessageMeta {
        GmailMessageMeta(id: id, threadId: "t-\(id)", labelIds: labels, snippet: "s",
                         internalDate: String(2_000_000 - age), sizeEstimate: 1, payload: nil)
    }

    /// Gmail's labels for these tests, and `n` messages, newest first, all in the Inbox.
    private func api(_ n: Int) -> FakeGmailAPI {
        let a = FakeGmailAPI()
        a.historyId = "500"
        a.labels = ["INBOX", "UNREAD", "STARRED", "SPAM", "TRASH"].map { GmailLabel(id: $0, name: $0, type: "system") }
            + [GmailLabel(id: "Label_1", name: "Receipts", type: "user")]
        a.messages = (0..<n).map { meta("m\($0)", ["INBOX"], age: $0) }
        return a
    }

    private func engine(_ a: FakeGmailAPI, _ s: MailStore) -> SyncEngine {
        SyncEngine(api: a, store: s, accountId: account)
    }

    /// Everything stored and the backfill stamped, as an account is before Gmail loses its history.
    private func synced(_ a: FakeGmailAPI, _ s: MailStore) async throws -> SyncEngine {
        let e = engine(a, s)
        try await e.initialSync(count: a.messages.count)
        let first = try await e.backfillPass(pace: .zero, sleep: noSleep)
        XCTAssertEqual(first, .complete)
        return e
    }

    private func setGmail(_ a: FakeGmailAPI, _ id: String, _ labels: [String]) {
        let i = a.messages.firstIndex { $0.id == id }!
        a.messages[i] = meta(id, labels, age: i)
    }

    private func labels(_ s: MailStore, _ id: String) async throws -> Set<String> {
        try await s.labelIDs(forMessage: id, accountId: account)
    }

    /// The whole point: archive, read, unread, star and a user label made at Gmail while the history was
    /// lost all arrive, and no stored message is fetched again. The listings all ask for Spam and Trash.
    func testARefreshReconcilesLabelsByListingThemNotByRefetchingStoredMail() async throws {
        let s = try await store(); let a = api(8)
        a.messages[3] = meta("m3", ["INBOX", "UNREAD"], age: 3)
        let e = try await synced(a, s)

        setGmail(a, "m1", [])                         // archived
        setGmail(a, "m2", ["INBOX", "Label_1"])       // filed
        setGmail(a, "m3", ["INBOX"])                  // read
        setGmail(a, "m4", ["INBOX", "UNREAD"])        // marked unread
        setGmail(a, "m5", ["INBOX", "STARRED"])       // starred
        try await s.requestBackfillRefresh(accountId: account)
        a.metadataRequestsReset()

        let pass = try await e.backfillPass(pace: .zero, sleep: noSleep)
        XCTAssertEqual(pass, .complete)
        let m1 = try await labels(s, "m1"); XCTAssertEqual(m1, [])
        let m2 = try await labels(s, "m2"); XCTAssertEqual(m2, ["INBOX", "Label_1"])
        let m3 = try await labels(s, "m3"); XCTAssertEqual(m3, ["INBOX"])
        let m4 = try await labels(s, "m4"); XCTAssertEqual(m4, ["INBOX", "UNREAD"])
        let m5 = try await labels(s, "m5"); XCTAssertEqual(m5, ["INBOX", "STARRED"])
        XCTAssertEqual(a.metadataRequests.flatMap { $0 }, [], "no stored message is fetched again")
        XCTAssertFalse(a.labelListings.isEmpty)
        XCTAssertTrue(a.labelListings.allSatisfy(\.includeSpamTrash),
                      "every listing must ask for Spam and Trash, or their mail would lose its labels")
        let state = try await s.syncState(accountId: account)
        XCTAssertEqual(state?.backfillRefresh, false, "the reconciliation ends the refresh")
        XCTAssertNotNil(state?.backfillCompletedAt)
    }

    /// An account already mid-sweep when this build arrives (the founder's MacBook, 2026-12-10, at
    /// 8.8%) has only the flag. Its next pass must reconcile, not resume re-fetching the mailbox.
    func testAnAccountAlreadyMidSweepTakesTheReconciliationOnItsNextPass() async throws {
        let s = try await store(); let a = api(30)
        let e = try await synced(a, s)
        try await s.requestBackfillRefresh(accountId: account)   // what the old fallback left behind
        setGmail(a, "m20", [])
        a.metadataRequestsReset()
        _ = try await e.backfillPass(pace: .zero, sleep: noSleep)
        let m20 = try await labels(s, "m20"); XCTAssertEqual(m20, [])
        XCTAssertEqual(a.metadataRequests.count, 0, "the old sweep would have asked for all 30 again")
    }

    /// The trap: a listing without `includeSpamTrash` leaves out every Spam and Trash message, and a
    /// reconciliation trusting it would strip their Unread, Starred and user labels.
    func testASpamMessageKeepsItsUnreadAndUserLabels() async throws {
        let s = try await store(); let a = api(4)
        a.messages[2] = meta("m2", ["SPAM", "UNREAD", "Label_1"], age: 2)
        a.messages[3] = meta("m3", ["TRASH", "STARRED"], age: 3)
        let e = try await synced(a, s)
        try await s.requestBackfillRefresh(accountId: account)
        _ = try await e.backfillPass(pace: .zero, sleep: noSleep)
        let m2 = try await labels(s, "m2"); XCTAssertEqual(m2, ["SPAM", "UNREAD", "Label_1"])
        let m3 = try await labels(s, "m3"); XCTAssertEqual(m3, ["TRASH", "STARRED"])
    }

    /// A change made here that has not reached Gmail yet (an archive still in the outbox) must not be
    /// undone by a listing that predates it; the flusher owns that message, as it does for an ingest.
    func testALocalChangeNotYetSentToGmailIsNotReverted() async throws {
        let s = try await store(); let a = api(4)
        let e = try await synced(a, s)
        try await s.applyLabelChange(messageID: "m1", accountId: account, add: [], remove: ["INBOX"])
        try await s.requestBackfillRefresh(accountId: account)
        _ = try await e.backfillPass(pace: .zero, sleep: noSleep)
        let m1 = try await labels(s, "m1")
        XCTAssertEqual(m1, [], "Gmail still lists it in the Inbox, but the local archive is not sent yet")
    }

    /// A delta can land between a label's listing and its application (they take turns in the lane). The
    /// delta's state is newer than the listing, so the listing must not overwrite it: nothing would ever
    /// correct it again, since that delta already consumed the history.
    func testADeltaBetweenAListingAndItsApplicationIsNotOverwritten() async throws {
        let s = try await store(); let a = api(4)
        let e = try await synced(a, s)
        try await s.requestBackfillRefresh(accountId: account)
        a.afterLabelListing = { [a] label in
            guard label == "INBOX" else { return }
            // Archived at Gmail after the Inbox listing was taken, and ingested by a delta at once.
            let i = a.messages.firstIndex { $0.id == "m2" }!
            a.messages[i] = GmailMessageMeta(id: "m2", threadId: "t-m2", labelIds: [], snippet: "s",
                                             internalDate: String(2_000_000 - i), sizeEstimate: 1, payload: nil)
            try? await e.ingestMessages(ids: ["m2"])
        }
        _ = try await e.backfillPass(pace: .zero, sleep: noSleep)
        let m2 = try await labels(s, "m2")
        XCTAssertEqual(m2, [], "the older Inbox listing must not put back what the newer delta removed")
    }

    /// Only the account whose history was lost is touched, even where another account holds the same id.
    func testOnlyTheReconciledAccountIsTouched() async throws {
        let s = try await store(); let a = api(3)
        try await s.upsertLabels([Label(id: "INBOX", name: "Inbox", type: "system", accountId: Account.migratedID),
                                  Label(id: "UNREAD", name: "Unread", type: "system", accountId: Account.migratedID)])
        try await s.upsertThreads([Thread(id: "t-m1", accountId: Account.migratedID)])
        try await s.upsertMessages([Message(id: "m1", threadId: "t-m1", accountId: Account.migratedID)],
                                   labels: [MessageLabel(messageId: "m1", labelId: "INBOX", accountId: Account.migratedID),
                                            MessageLabel(messageId: "m1", labelId: "UNREAD", accountId: Account.migratedID)])
        let e = try await synced(a, s)
        setGmail(a, "m1", [])
        try await s.requestBackfillRefresh(accountId: account)
        _ = try await e.backfillPass(pace: .zero, sleep: noSleep)
        let mine = try await labels(s, "m1"); XCTAssertEqual(mine, [])
        let other = try await s.labelIDs(forMessage: "m1", accountId: Account.migratedID)
        XCTAssertEqual(other, ["INBOX", "UNREAD"], "the other account's message with the same id is untouched")
    }

    /// Today's behavior, kept: a stored message Gmail no longer lists at all (deleted there while the
    /// history was lost) is neither deleted nor stripped. A listing is not proof of a deletion.
    func testAMessageGmailNoLongerListsKeepsWhatItHad() async throws {
        let s = try await store(); let a = api(4)
        let e = try await synced(a, s)
        a.messages.removeAll { $0.id == "m3" }
        try await s.requestBackfillRefresh(accountId: account)
        _ = try await e.backfillPass(pace: .zero, sleep: noSleep)
        let ids = Set(try await s.allMessageIDs(accountId: account))
        XCTAssertTrue(ids.contains("m3"))
        let m3 = try await labels(s, "m3"); XCTAssertEqual(m3, ["INBOX"])
    }

    /// A listing that fails part way leaves the refresh requested, so the next pass reconciles again.
    func testAFailedListingLeavesTheRefreshRequested() async throws {
        let s = try await store(); let a = api(4)
        let e = try await synced(a, s)
        try await s.requestBackfillRefresh(accountId: account)
        a.labelListErrors = ["UNREAD": .http(status: 500, body: "backend error")]
        do {
            _ = try await e.backfillPass(pace: .zero, sleep: noSleep)
            XCTFail("the failed listing must surface")
        } catch {}
        let state = try await s.syncState(accountId: account)
        XCTAssertEqual(state?.backfillRefresh, true)
        XCTAssertNil(state?.backfillCompletedAt)
    }

    /// The sidebar badge is computed from the labels, so it is right once they are.
    func testTheInboxUnreadCountMatchesGmailAfterwards() async throws {
        let s = try await store(); let a = api(6)
        let e = try await synced(a, s)
        setGmail(a, "m0", ["INBOX", "UNREAD"])
        setGmail(a, "m1", ["INBOX", "UNREAD"])
        setGmail(a, "m2", ["UNREAD"])            // unread but archived: not an Inbox count
        setGmail(a, "m3", ["INBOX", "UNREAD", "TRASH"])
        try await s.requestBackfillRefresh(accountId: account)
        _ = try await e.backfillPass(pace: .zero, sleep: noSleep)
        let counts = try await s.unreadMessageCounts(accounts: [account])
        XCTAssertEqual(counts["INBOX"], 2)
    }

    /// The sidebar says "Updating mail" while this runs, then whatever the pass does next.
    func testThePassSaysItIsUpdatingWhileItReconciles() async throws {
        let s = try await store(); let a = api(4)
        let e = try await synced(a, s)
        try await s.requestBackfillRefresh(accountId: account)
        // Recorded in the callback itself: a Task per callback could land late, or out of order.
        let phases = Recorded()
        let ticks = Recorded()
        _ = try await e.backfillPass(pace: .zero, sleep: noSleep,
                                     onProgress: { done, total in ticks.add("\(done)/\(total)") },
                                     onUpdating: { updating in phases.add(updating ? "updating" : "downloading") })
        XCTAssertEqual(phases.all, ["updating", "downloading"])
        XCTAssertFalse(ticks.all.isEmpty)
    }

    /// What the 404 is logged with: how long since the cursor last moved, which the store now keeps
    /// when it moves (and only then, so an idle tick still writes nothing).
    func testTheCursorRecordsWhenItLastMoved() async throws {
        let s = try await store(); let a = api(2)
        let e = try await synced(a, s)
        let first = try await s.syncState(accountId: account)
        let moved = try XCTUnwrap(first?.lastDeltaAt, "Phase 1 moved the cursor")
        XCTAssertLessThan(Date().timeIntervalSince(moved), 5)
        a.newHistoryId = "500"   // the same id: nothing changed at Gmail
        try await e.incrementalDelta()
        let idle = try await s.syncState(accountId: account)
        XCTAssertEqual(idle?.lastDeltaAt, moved, "an idle tick must not write")
    }

    func testTheLogLinesNameTimesAndCountsOnly() {
        XCTAssertEqual(SyncEngine.historyGoneLine(cursorMovedAgo: 61.4, lastCheckAgo: 59.6),
                       "history gone cursorMoved=61s lastCheck=60s")
        XCTAssertEqual(SyncEngine.historyGoneLine(cursorMovedAgo: nil, lastCheckAgo: nil),
                       "history gone cursorMoved=unknown lastCheck=none-this-launch")
        XCTAssertEqual(SyncEngine.reconcileLine(labels: 14, listed: 300_000,
                                                change: LabelMembershipChange(added: 3, removed: 120, skipped: 1),
                                                elapsed: .milliseconds(184_250)),
                       "history gone reconcile labels=14 listed=300000 added=3 removed=120 skipped=1 ms=184250")
    }

    /// An ordinary pass (no refresh) lists no labels at all.
    func testAnOrdinaryPassListsNoLabels() async throws {
        let s = try await store(); let a = api(4)
        _ = try await synced(a, s)
        XCTAssertTrue(a.labelListings.isEmpty)
    }
}

actor Phases {
    private(set) var all: [String] = []
    func add(_ s: String) { all.append(s) }
}

/// Records synchronously, from any thread, in call order.
final class Recorded: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []
    func add(_ s: String) { lock.withLock { items.append(s) } }
    var all: [String] { lock.withLock { items } }
}
