import XCTest
@testable import GmailSync
import GmailAPI
import MailStore

/// A pass reuses a recent listing instead of listing the whole mailbox again (2026-11-10 product
/// review: an incomplete pass was followed a minute later by another 271-page listing).
final class BackfillListingTests: XCTestCase {
    private let account = "second"

    private func setup(_ n: Int) async throws -> (MailStore, FakeGmailAPI) {
        let s = try MailStore()
        try await s.upsertAccount(Account(id: account, email: "b@example.com", sortIndex: 1))
        let a = FakeGmailAPI()
        a.historyId = "500"
        a.messages = (0..<n).map { i in
            GmailMessageMeta(id: "m\(i)", threadId: "t\(i)", labelIds: ["INBOX"], snippet: "s",
                             internalDate: String(2_000_000 - i), sizeEstimate: 1, payload: nil)
        }
        return (s, a)
    }

    private let noSleep: @Sendable (Duration) async -> Void = { _ in }

    func testThePassAfterAnIncompleteOneReusesTheListing() async throws {
        let (s, a) = try await setup(4 + 30)
        let listings = BackfillListings()
        let e = SyncEngine(api: a, store: s, accountId: account, listings: listings)
        try await e.initialSync(count: 4)
        a.metadataErrors = [.http(status: 403, body: "rateLimitExceeded")]
        let first = try await e.backfillPass(pace: .zero, sleep: noSleep)
        XCTAssertEqual(first, .incomplete(fetched: 20, refused: 1))
        let second = try await e.backfillPass(pace: .zero, sleep: noSleep)
        XCTAssertEqual(second, .complete)
        XCTAssertEqual(a.listAllCalls, 1, "the second pass listed the whole mailbox again")
        let count = try await s.allMessageIDs(accountId: account).count
        XCTAssertEqual(count, 34)
        let kept = await listings.recent(account)
        XCTAssertNil(kept, "a completed backfill keeps no listing")
    }

    /// The other side of review M1's rule: a reopen BEFORE the listing was taken is already in it, so
    /// the listing is still reused. Only a reopen after it makes the next pass list again.
    func testAReopenBeforeTheListingStillLetsItBeReused() async throws {
        let (s, a) = try await setup(4 + 30)
        let listings = BackfillListings()
        let e = SyncEngine(api: a, store: s, accountId: account, listings: listings)
        try await e.initialSync(count: 4)
        try await s.reopenBackfill(accountId: account)
        try await Task.sleep(for: .milliseconds(5))
        a.metadataErrors = [.http(status: 403, body: "rateLimitExceeded")]
        _ = try await e.backfillPass(pace: .zero, sleep: noSleep)
        let second = try await e.backfillPass(pace: .zero, sleep: noSleep)
        XCTAssertEqual(a.listAllCalls, 1, "a listing taken after the reopen was thrown away")
        XCTAssertEqual(second, .complete)
    }

    /// A refresh exists to see the mailbox as it is now, so it never reuses a listing.
    func testARefreshListsAfresh() async throws {
        let (s, a) = try await setup(4 + 10)
        let listings = BackfillListings()
        let e = SyncEngine(api: a, store: s, accountId: account, listings: listings)
        try await e.initialSync(count: 4)
        await listings.keep(.init(ids: ["m0"], listedAt: Date()), for: account)
        a.throwHistoryTooOld = true
        try await e.incrementalDelta()
        let state = try await s.syncState(accountId: account)
        XCTAssertEqual(state?.backfillRefresh, true)
        _ = try await e.backfillPass(pace: .zero, sleep: noSleep)
        XCTAssertEqual(a.listAllCalls, 1, "the refresh used the kept listing")
    }

    /// Without a store for listings (tests, the developer CLI), every pass lists, as before.
    func testWithoutListingsEveryPassLists() async throws {
        let (s, a) = try await setup(4 + 30)
        let e = SyncEngine(api: a, store: s, accountId: account)
        try await e.initialSync(count: 4)
        a.metadataErrors = [.http(status: 403, body: "rateLimitExceeded")]
        _ = try await e.backfillPass(pace: .zero, sleep: noSleep)
        _ = try await e.backfillPass(pace: .zero, sleep: noSleep)
        XCTAssertEqual(a.listAllCalls, 2)
    }

    func testAListingIsReusedOnlyWhileRecent() async {
        let listings = BackfillListings()
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        await listings.keep(.init(ids: ["x"], listedAt: t0), for: "a")
        let fresh = await listings.recent("a", now: t0.addingTimeInterval(29 * 60))
        XCTAssertEqual(fresh?.ids, ["x"])
        let stale = await listings.recent("a", now: t0.addingTimeInterval(31 * 60))
        XCTAssertNil(stale)
        let other = await listings.recent("b", now: t0)
        XCTAssertNil(other, "listings are per account")
    }

    /// Correctness review M1 (2026-11-11): the new-mail check reopens the backfill when Gmail would not
    /// serve a new message. A listing taken before that reopen does not contain the message, so reusing
    /// it could never be stamped complete, and three such passes parked the account for the session.
    /// A pass lists afresh after a reopen, finds the message, and completes.
    func testAReopenAfterTheListingMakesTheNextPassListAfresh() async throws {
        let (s, a) = try await setup(4 + 30)
        let listings = BackfillListings()
        let e = SyncEngine(api: a, store: s, accountId: account, listings: listings)
        try await e.initialSync(count: 4)
        a.metadataErrors = [.http(status: 403, body: "rateLimitExceeded")]
        _ = try await e.backfillPass(pace: .zero, sleep: noSleep)          // incomplete; listing kept
        try await Task.sleep(for: .milliseconds(5))
        // A new message the delta could not fetch, so it reopened the backfill.
        a.messages.insert(GmailMessageMeta(id: "new", threadId: "tn", labelIds: ["INBOX"], snippet: "s",
                                           internalDate: String(3_000_000), sizeEstimate: 1, payload: nil), at: 0)
        try await s.reopenBackfill(accountId: account)
        let second = try await e.backfillPass(pace: .zero, sleep: noSleep)
        XCTAssertEqual(a.listAllCalls, 2, "the pass after a reopen reused a listing that predates it")
        XCTAssertEqual(second, .complete)
        let ids = try await s.allMessageIDs(accountId: account)
        XCTAssertTrue(ids.contains("new"), "the message the reopen was for never arrived")
    }
}
