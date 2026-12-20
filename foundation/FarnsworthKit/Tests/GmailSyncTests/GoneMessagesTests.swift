import XCTest
@testable import GmailSync
import GmailAPI
import MailStore

/// A message Gmail answers 404 for is GONE, not rate limited. Every test syncs the SECOND account,
/// with the first holding its own copy of the same ids where deletion is involved, because every
/// scoped call defaults to the migrated account and a one-account fixture cannot see the parameter.
final class GoneMessagesTests: XCTestCase {
    private let account = "second"

    private func store() async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertAccount(Account(id: account, email: "b@example.com", sortIndex: 1))
        return s
    }

    private func meta(_ id: String, _ i: Int) -> GmailMessageMeta {
        GmailMessageMeta(id: id, threadId: "t-\(id)", labelIds: ["INBOX"], snippet: "s",
                         internalDate: String(2_000_000 - i), sizeEstimate: 1, payload: nil)
    }

    private func api(_ ids: [String]) -> FakeGmailAPI {
        let a = FakeGmailAPI()
        a.historyId = "500"
        a.messages = ids.enumerated().map { meta($1, $0) }
        return a
    }

    private let noSleep: @Sendable (Duration) async -> Void = { _ in }

    /// Synced, backfilled and stamped on BOTH accounts, so a deletion scoped to the wrong account, or
    /// unscoped, is visible.
    private func synced(_ ids: [String]) async throws -> (MailStore, FakeGmailAPI, SyncEngine) {
        let s = try await store()
        let primaryAPI = api(ids)
        let primary = SyncEngine(api: primaryAPI, store: s)
        try await primary.initialSync(count: ids.count)
        _ = try await primary.backfillPass(pace: .zero, sleep: noSleep)
        let a = api(ids)
        let e = SyncEngine(api: a, store: s, accountId: account)
        try await e.initialSync(count: ids.count)
        let pass = try await e.backfillPass(pace: .zero, sleep: noSleep)
        XCTAssertEqual(pass, .complete)
        return (s, a, e)
    }

    /// The history says "m1 changed" (a draft autosave, say) but by the time we fetch it Gmail has
    /// deleted it. That is a deletion, not a message owed to the backfill.
    func testADeltaWhoseFetchReportsGoneDeletesTheStoredCopyAndKeepsTheBackfillStamp() async throws {
        let (s, a, e) = try await synced(["m0", "m1", "m2"])
        let before = try await s.syncState(accountId: account)
        let stamp = try XCTUnwrap(before?.backfillCompletedAt)
        a.historyRecords = [GmailHistoryRecord(labelsAdded: [.init(message: .init(id: "m1"))])]
        a.newHistoryId = "600"
        a.gone = ["m1"]
        try await e.incrementalDelta()

        let state = try await s.syncState(accountId: account)
        XCTAssertEqual(state?.historyId, "600")
        XCTAssertEqual(state?.backfillCompletedAt, stamp, "a gone message must not reopen the backfill")
        let mine = Set(try await s.allMessageIDs(accountId: account))
        XCTAssertEqual(mine, ["m0", "m2"], "the stored copy of a gone message is deleted")
        let theirs = Set(try await s.allMessageIDs(accountId: Account.migratedID))
        XCTAssertEqual(theirs, ["m0", "m1", "m2"], "the other account's same id is untouched")
    }

    /// Listed when the pass began, deleted before its chunk was fetched: the pass still completes,
    /// because the id will simply drop out of the next listing.
    func testABackfillPassWithAGoneIDCanStillStampCompletion() async throws {
        let s = try await store()
        let a = api(["m0", "m1", "m2", "m3"])
        let e = SyncEngine(api: a, store: s, accountId: account)
        try await e.initialSync(count: 2)
        a.gone = ["m3"]
        let pass = try await e.backfillPass(pace: .zero, sleep: noSleep)
        XCTAssertEqual(pass, .complete)
        let state = try await s.syncState(accountId: account)
        XCTAssertNotNil(state?.backfillCompletedAt)
        let ids = Set(try await s.allMessageIDs(accountId: account))
        XCTAssertEqual(ids, ["m0", "m1", "m2"])
    }

    /// Progress counts a gone id as done, so a pass that completes reports total == done.
    func testBackfillProgressCountsAGoneIDAsDone() async throws {
        let s = try await store()
        let a = api(["m0", "m1", "m2", "m3"])
        let e = SyncEngine(api: a, store: s, accountId: account)
        try await e.initialSync(count: 2)
        a.gone = ["m3"]
        final class Box: @unchecked Sendable { var last: (Int, Int)? }
        let box = Box()
        _ = try await e.backfillPass(pace: .zero, sleep: noSleep, onProgress: { box.last = ($0, $1) })
        XCTAssertEqual(box.last?.0, 4)
        XCTAssertEqual(box.last?.1, 4)
    }

    /// Search: a hit deleted before we fetched it is skipped, and the rest still land.
    func testIngestMessagesSkipsAGoneID() async throws {
        let s = try await store()
        let a = api(["m0", "m1"])
        a.gone = ["m1"]
        try await SyncEngine(api: a, store: s, accountId: account).ingestMessages(ids: ["m0", "m1"])
        let ids = Set(try await s.allMessageIDs(accountId: account))
        XCTAssertEqual(ids, ["m0"])
    }
}
