import XCTest
import GmailAPI
import MailStore
@testable import GmailSync

final class SearchTests: XCTestCase {
    func testHybridMergeAndServerOnly() async throws {
        let store = try MailStore()
        try await store.upsertThreads([Thread(id: "T1")])
        try await store.upsertMessages([
            Message(id: "M1", threadId: "T1", subject: "budget review"),   // matches local FTS "budget"
            Message(id: "M2", threadId: "T1", subject: "unrelated"),       // in store, body-only server hit
        ])
        let api = FakeGmailAPI()
        api.searchIDs = ["M2", "M3"]   // M2 in store (merge), M3 not (server-only)

        let results = try await Search(api: api, store: store, accountId: Account.migratedID).run("budget")
        XCTAssertEqual(Set(results.matched.map(\.id)), ["M1", "M2"])
        XCTAssertEqual(results.serverOnlyIDs, ["M3"])
        XCTAssertNil(results.serverError)
    }

    /// GRE-585. When Gmail's half failed, `run` threw, so `LiveSearch` dropped the account's LOCAL hits
    /// too and the list emptied under "No results". The local half answered; its hits must survive,
    /// and the server's failure must be reported rather than read as "Gmail found nothing".
    func testAFailedServerHalfKeepsTheLocalHitsAndReportsTheFailure() async throws {
        let store = try MailStore()
        try await store.upsertThreads([Thread(id: "T1")])
        try await store.upsertMessages([Message(id: "M1", threadId: "T1", subject: "budget review")])
        let api = FakeGmailAPI()
        api.searchError = .http(status: 503, body: "")

        let results = try await Search(api: api, store: store, accountId: Account.migratedID).run("budget")

        XCTAssertEqual(results.matched.map(\.id), ["M1"], "the local hits were dropped with the server half")
        XCTAssertEqual(results.serverOnlyIDs, [])
        XCTAssertNotNil(results.serverError, "a failed Gmail half read as Gmail finding nothing")
    }
}

/// GRE-205. `LiveSearch` builds one `Search` per account and fans out over the ones in scope; this is
/// the mispairing that fan-out alone does not fix. `ingestAndFetch` is the one place `Search` builds a
/// `SyncEngine`, and it used to be built with no `accountId` at all: `SyncEngine(api: api, store:
/// store)`, defaulting to `Account.migratedID`. With one account that default was merely redundant;
/// with two it silently stamps a hit found in the SECOND account's Gmail as the FIRST account's mail,
/// which is data corruption rather than a display bug.
final class SearchAccountScopingTests: XCTestCase {
    private func twoAccountStore() async throws -> MailStore {
        let store = try MailStore()
        try await store.upsertAccount(Account(id: "second", email: "b@example.com", sortIndex: 1))
        for account in [Account.migratedID, "second"] {
            try await store.upsertLabels([Label(id: "INBOX", name: "Inbox", type: "system", accountId: account)])
        }
        return store
    }

    func testAServerOnlyHitIsIngestedUnderTheSearchingAccountNotTheDefault() async throws {
        let store = try await twoAccountStore()
        let api = FakeGmailAPI()
        api.searchIDs = ["m-second"]
        api.messages = [GmailMessageMeta(id: "m-second", threadId: "t-second")]

        let search = Search(api: api, store: store, accountId: "second")
        let results = try await search.run("anything")
        XCTAssertEqual(results.serverOnlyIDs, ["m-second"], "the fixture must produce a server-only hit to ingest")

        let ingested = try await search.ingestAndFetch(results.serverOnlyIDs)

        XCTAssertEqual(ingested.map(\.id), ["m-second"],
                       "the hit was not readable back under the account that searched for it")
        let underSecond = try await store.message(id: "m-second", accountId: "second")
        XCTAssertEqual(underSecond?.accountId, "second",
                       "a server-only hit found in the SEARCHING account's mailbox was ingested under it")
        let underMigrated = try await store.message(id: "m-second", accountId: Account.migratedID)
        XCTAssertNil(underMigrated,
                     "the hit was mis-filed under the default (migrated) account instead of the one that found it")
    }
}

/// Bounding the server half (GRE-389 review I-4).
///
/// `searchMessageIDs` paged to exhaustion at 500 ids a page, then `run` did a serial store read per
/// id, then the app ingested all of them, then read them back serially again. Invisible on the
/// founder's ~250-message mailbox; on 200k a common word is hundreds of API pages and tens of
/// thousands of SQLite round trips, uncancelled, and a second Enter stacks another.
final class SearchLimitTests: XCTestCase {
    func testTheServerQueryIsAskedForNoMoreThanTheLimit() async throws {
        let api = FakeGmailAPI()
        api.searchIDs = (0..<1000).map { "m\($0)" }
        let store = try MailStore()

        _ = try await Search(api: api, store: store, accountId: Account.migratedID).run("common", limit: 50)

        XCTAssertEqual(api.lastSearchLimit, 50, "the cap must reach the API, not just trim afterwards")
    }

    /// A store holding `count` messages that all match "alpha", newest last.
    private func localStore(count: Int) async throws -> (MailStore, [String]) {
        let s = try MailStore()
        try await s.upsertLabels([Label(id: "INBOX", name: "Inbox", type: "system")])
        try await s.upsertThreads((0..<count).map { Thread(id: "t\($0)") })
        let msgs = (0..<count).map {
            Message(id: "m\($0)", threadId: "t\($0)", sender: "zeta@qq.example", subject: "alpha \($0)",
                    internalDate: Date(timeIntervalSince1970: TimeInterval($0)))
        }
        try await s.upsertMessages(msgs)
        return (s, msgs.map(\.id))
    }

    func testAServerOnlyHitSurvivesWhenLocalMatchesFillTheCap() async throws {
        // The cap was applied to a set ordered by date over LOCAL messages only. A server-only id has
        // no local row and therefore no date, so it could not participate in that ordering — and once
        // local matches saturated the cap, the server-only list became `prefix(0)` and EVERY one was
        // dropped, however new. The user searches, Gmail finds the mail, and it is not in the list,
        // with nothing indicating truncation.
        //
        // The branch had no test for this at all: both cap tests ran against an EMPTY store, so
        // `matched` was always [] and the FAKE's own prefix satisfied them. Deleting the production
        // truncation left them green.
        let (store, localIDs) = try await localStore(count: 3)
        let api = FakeGmailAPI()
        // Newest FIRST, which is the order Gmail returns and where a just-arrived message would sit.
        // Putting it last only proved the fake truncates at `limit` before production code sees it.
        api.searchIDs = ["brand-new-from-gmail"] + localIDs

        let results = try await Search(api: api, store: store, accountId: Account.migratedID).run("alpha", limit: 3)

        XCTAssertEqual(results.serverOnlyIDs, ["brand-new-from-gmail"],
                       "a server-only hit was dropped because local matches filled the cap")
    }

    func testEachHalfIsCappedAndTheUnionIsLeftToTheCaller() async throws {
        // `run` caps each half at `limit` and deliberately does NOT cap the union — the two halves
        // cannot be ranked against each other until the server-only side has been ingested and has
        // dates. So the union can reach 2x`limit` here, which is bounded work, and `Search.ranked`
        // does the real cap afterwards.
        let (store, localIDs) = try await localStore(count: 50)
        let api = FakeGmailAPI()
        api.searchIDs = localIDs                     // the server's first 10 are the OLDEST ten

        let results = try await Search(api: api, store: store, accountId: Account.migratedID).run("alpha", limit: 10)

        XCTAssertLessThanOrEqual(results.matched.count, 20, "each half capped at 10")
        XCTAssertGreaterThanOrEqual(results.matched.count, 10, "the local half must be full")
        XCTAssertTrue(results.serverOnlyIDs.isEmpty, "every server id is already local here")
    }

    func testRankedKeepsTheNewestAcrossBothHalves() async throws {
        // The cap that actually reaches the user. A server-only message ingested moments ago must be
        // able to outrank local matches — under the old union cap it could not even be a candidate.
        let old1 = Message(id: "old1", threadId: "t1", internalDate: Date(timeIntervalSince1970: 10))
        let old2 = Message(id: "old2", threadId: "t2", internalDate: Date(timeIntervalSince1970: 20))
        let justArrived = Message(id: "new", threadId: "t3", internalDate: Date(timeIntervalSince1970: 999))

        let top = Search.ranked([old1, old2, justArrived], limit: 2)

        XCTAssertEqual(top.map(\.id), ["new", "old2"])
    }

    func testTheLimitBoundsTheServerOnlyWorkThatFollows() async throws {
        // The cap is not only about API pages. Every id that comes back becomes a serial store read
        // here and an ingest + another read in the app, so an uncapped id list multiplies downstream.
        let api = FakeGmailAPI()
        api.searchIDs = (0..<1000).map { "m\($0)" }
        let store = try MailStore()

        let results = try await Search(api: api, store: store, accountId: Account.migratedID).run("common", limit: 10)

        XCTAssertLessThanOrEqual(results.serverOnlyIDs.count, 10)
    }
}

extension SearchLimitTests {
    func testRankedBreaksDateTiesDeterministically() async throws {
        // `sorted(by:)` is not guaranteed stable, so without an explicit tie-break WHICH of two
        // equal-dated messages survives the cut is unspecified — and the cut is exactly where it shows.
        let t = Date(timeIntervalSince1970: 500)
        let a = Message(id: "a", threadId: "t1", internalDate: t)
        let b = Message(id: "b", threadId: "t2", internalDate: t)

        XCTAssertEqual(Search.ranked([a, b], limit: 1).map(\.id), ["b"])
        XCTAssertEqual(Search.ranked([b, a], limit: 1).map(\.id), ["b"],
                       "input order must not decide which tied message survives")
    }

    func testRankedAnswersANonPositiveLimit() async throws {
        // `prefix` traps on a negative limit, and this is public with no stated precondition.
        let m = Message(id: "a", threadId: "t1", internalDate: Date(timeIntervalSince1970: 1))
        XCTAssertTrue(Search.ranked([m], limit: 0).isEmpty)
        XCTAssertTrue(Search.ranked([m], limit: -5).isEmpty)
    }
}
