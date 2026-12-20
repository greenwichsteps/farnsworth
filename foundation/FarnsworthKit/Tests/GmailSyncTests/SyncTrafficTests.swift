import XCTest
@testable import GmailSync
import GmailAPI
import MailStore

/// GRE-584: new mail before history. Live, a new-mail check landing while a backfill batch was in
/// flight was refused by Gmail's per-user concurrency limit (16 times in 27).
final class SyncTrafficTests: XCTestCase {
    private actor Flag {
        var on = false
        func set() { on = true }
    }

    func testTheBackfillWaitsWhileANewMailCheckRuns() async throws {
        let t = SyncTraffic(tick: .milliseconds(5))
        await t.enterForeground("a")
        let entered = Flag()
        let backfill = Task { try await t.enterBackground("a"); await entered.set() }
        try await Task.sleep(for: .milliseconds(80))
        let early = await entered.on
        XCTAssertFalse(early, "no backfill request while a new-mail check runs")
        await t.leaveForeground("a")
        try await backfill.value
        let late = await entered.on
        XCTAssertTrue(late)
    }

    func testANewMailCheckWaitsOnlyForTheRequestInFlight() async throws {
        let t = SyncTraffic(tick: .milliseconds(5))
        try await t.enterBackground("a")
        let entered = Flag()
        let check = Task { await t.enterForeground("a"); await entered.set() }
        try await Task.sleep(for: .milliseconds(80))
        let early = await entered.on
        XCTAssertFalse(early, "the request in flight finishes first")
        await t.leaveBackground("a")
        await check.value
        let late = await entered.on
        XCTAssertTrue(late)
    }

    /// A waiting check is ahead of the backfill's NEXT request, not just the one in flight.
    func testAWaitingCheckGoesBeforeTheNextBackfillRequest() async throws {
        let t = SyncTraffic(tick: .milliseconds(5))
        try await t.enterBackground("a")
        let check = Task { await t.enterForeground("a") }
        try await Task.sleep(for: .milliseconds(30))
        await t.leaveBackground("a")
        await check.value
        let next = Flag()
        let backfill = Task { try await t.enterBackground("a"); await next.set() }
        try await Task.sleep(for: .milliseconds(60))
        let early = await next.on
        XCTAssertFalse(early, "the check holds the lane until it leaves")
        await t.leaveForeground("a")
        try await backfill.value
        let idle = await t.isIdle("a")
        XCTAssertFalse(idle, "the backfill now holds it")
        await t.leaveBackground("a")
    }

    func testAccountsDoNotWaitForEachOther() async throws {
        let t = SyncTraffic(tick: .milliseconds(5))
        await t.enterForeground("a")
        try await t.enterBackground("b")   // returns at once
        await t.leaveBackground("b")
        await t.leaveForeground("a")
        let idleA = await t.isIdle("a"), idleB = await t.isIdle("b")
        XCTAssertTrue(idleA && idleB)
    }

    /// End to end: a backfill and repeated new-mail checks on one account at once. With the lane, no
    /// history call ever lands while a metadata request is in flight.
    func testANewMailCheckNeverOverlapsABackfillRequest() async throws {
        let s = try MailStore()
        try await s.upsertAccount(Account(id: "second", email: "b@example.com", sortIndex: 1))
        let a = FakeGmailAPI()
        a.historyId = "500"
        a.messages = (0..<64).map { i in
            GmailMessageMeta(id: "m\(i)", threadId: "t\(i)", labelIds: ["INBOX"], snippet: "s",
                             internalDate: String(2_000_000 - i), sizeEstimate: 1, payload: nil)
        }
        let traffic = SyncTraffic(tick: .milliseconds(2))
        a.traffic = traffic; a.trafficAccount = "second"
        let e = SyncEngine(api: a, store: s, accountId: "second", traffic: traffic)
        try await e.initialSync(count: 4)
        a.metadataDelay = .milliseconds(15)
        let backfill = Task { try await e.backfillPass(pace: .milliseconds(1), sleep: { try? await Task.sleep(for: $0) }) }
        for _ in 0..<12 {
            try await e.incrementalDelta()
            try await Task.sleep(for: .milliseconds(7))
        }
        _ = try await backfill.value
        XCTAssertGreaterThanOrEqual(a.historyCalls, 12)
        XCTAssertEqual(a.historyDuringMetadata, 0, "a new-mail check landed during a backfill request")
    }

    // MARK: every request, not only the new-mail check (2026-11-10 product review)

    private actor Order {
        var events: [String] = []
        func add(_ e: String) { events.append(e) }
    }

    /// Opening an email (or any request not the backfill's) waits only for the backfill's request in
    /// flight, and the backfill's next request waits for it.
    func testAnyOtherRequestGoesBeforeTheBackfillsNext() async throws {
        let t = SyncTraffic(tick: .milliseconds(2))
        let order = Order()
        let backfill = Task {
            try await SyncTraffic.$backfillAccount.withValue("a") {
                try await t.request(account: "a") {
                    await order.add("backfill 1 start"); try await Task.sleep(for: .milliseconds(40)); await order.add("backfill 1 end")
                }
                try await t.request(account: "a") { await order.add("backfill 2") }
            }
        }
        try await Task.sleep(for: .milliseconds(10))
        let open = Task {
            try await t.request(account: "a") {
                await order.add("open start"); try await Task.sleep(for: .milliseconds(40)); await order.add("open end")
            }
        }
        _ = try await backfill.value; _ = try await open.value
        let events = await order.events
        XCTAssertEqual(events, ["backfill 1 start", "backfill 1 end", "open start", "open end", "backfill 2"])
        let idle = await t.isIdle("a")
        XCTAssertTrue(idle)
    }

    /// Another account's backfill does not hold this account's requests, and a client with no account
    /// (sign-in's own check, before the account exists) is not held at all.
    func testTheLaneIsPerAccountAndNilIsNotPaced() async throws {
        let t = SyncTraffic(tick: .milliseconds(2))
        let order = Order()
        let backfill = Task {
            try await SyncTraffic.$backfillAccount.withValue("a") {
                try await t.request(account: "a") { try await Task.sleep(for: .milliseconds(60)); await order.add("backfill a") }
            }
        }
        try await Task.sleep(for: .milliseconds(10))
        try await t.request(account: "b") { await order.add("b") }
        try await t.request(account: nil) { await order.add("none") }
        _ = try await backfill.value
        let events = await order.events
        XCTAssertEqual(events, ["b", "none", "backfill a"])
    }

    /// The backfill's listing of every id is in the lane too, page by page: the review found 271
    /// listing requests back to back outside it, and the new-mail check refused under them.
    func testANewMailCheckNeverOverlapsTheBackfillsListing() async throws {
        let s = try MailStore()
        try await s.upsertAccount(Account(id: "second", email: "b@example.com", sortIndex: 1))
        let a = FakeGmailAPI()
        a.historyId = "500"
        a.messages = (0..<24).map { i in
            GmailMessageMeta(id: "m\(i)", threadId: "t\(i)", labelIds: ["INBOX"], snippet: "s",
                             internalDate: String(2_000_000 - i), sizeEstimate: 1, payload: nil)
        }
        let traffic = SyncTraffic(tick: .milliseconds(2))
        a.traffic = traffic; a.trafficAccount = "second"
        let e = SyncEngine(api: a, store: s, accountId: "second", traffic: traffic)
        try await e.initialSync(count: 4)
        a.listDelay = .milliseconds(60)
        let backfill = Task { try await e.backfillPass(pace: .zero, sleep: { _ in }) }
        try await Task.sleep(for: .milliseconds(10))
        for _ in 0..<5 {
            try await e.incrementalDelta()
            try await Task.sleep(for: .milliseconds(5))
        }
        _ = try await backfill.value
        XCTAssertEqual(a.historyDuringList, 0, "a new-mail check ran while the backfill was listing")
        XCTAssertGreaterThanOrEqual(a.historyCalls, 5)
    }

    // MARK: a refusal stops the backfill for a while (live: Gmail's limit remembers)

    /// After Gmail refused a request that was not the backfill's, the backfill waits out the cooldown;
    /// everything else goes at once.
    func testARefusalHoldsTheBackfillButNothingElse() async throws {
        let t = SyncTraffic(tick: .milliseconds(5))
        await t.refused("a", first: .milliseconds(120))
        let clock = ContinuousClock()
        let started = clock.now
        try await t.request(account: "a") {}
        let foregroundWait = clock.now - started
        XCTAssertLessThan(foregroundWait, .milliseconds(60), "a foreground request waited on the cooldown")
        try await SyncTraffic.$backfillAccount.withValue("a") { try await t.request(account: "a") {} }
        XCTAssertGreaterThanOrEqual(clock.now - started, .milliseconds(110), "the backfill went during the cooldown")
        let other = clock.now
        try await SyncTraffic.$backfillAccount.withValue("b") { try await t.request(account: "b") {} }
        XCTAssertLessThan(clock.now - other, .milliseconds(60), "another account's backfill was held")
    }

    /// A refusal while a cooldown runs, or soon after, doubles it, up to `maxCooldown`; a refusal long
    /// after starts again from the first length.
    func testRepeatedRefusalsLengthenTheCooldown() async throws {
        let t = SyncTraffic(tick: .milliseconds(5))
        let now = ContinuousClock.now
        await t.refused("a", first: .milliseconds(100), now: now)
        await t.refused("a", first: .milliseconds(100), now: now + .milliseconds(50))
        let during = await t.cooldownLength("a")
        XCTAssertEqual(during, .milliseconds(100), "a refusal during the cooldown (the same episode) lengthened it")
        await t.refused("a", first: .milliseconds(100), now: now + .milliseconds(130))
        let after = await t.cooldownLength("a")
        XCTAssertEqual(after, .milliseconds(200), "a refusal soon after the cooldown did not double it")
        let later = ContinuousClock.now + .seconds(10)
        await t.refused("a", first: .milliseconds(100), now: later)
        let fresh = await t.cooldownLength("a")
        XCTAssertEqual(fresh, .milliseconds(100), "a refusal long after the last did not start over")
    }

    /// The backfill's requests are spaced, so a relaunch's listing does not go out back to back.
    func testBackfillRequestsAreSpaced() async throws {
        let t = SyncTraffic(tick: .milliseconds(2), backgroundSpacing: .milliseconds(40))
        let clock = ContinuousClock()
        let started = clock.now
        try await SyncTraffic.$backfillAccount.withValue("a") {
            for _ in 0..<4 { try await t.request(account: "a") {} }
        }
        XCTAssertGreaterThanOrEqual(clock.now - started, .milliseconds(115), "four backfill requests were not spaced")
        let other = clock.now
        for _ in 0..<4 { try await t.request(account: "a") {} }
        XCTAssertLessThan(clock.now - other, .milliseconds(60), "other requests were spaced too")
    }

    /// Review L1 (2026-11-11): a cancelled check stops waiting at once instead of spinning until the
    /// backfill's request in flight finishes, and leaves no count behind.
    func testACancelledCheckStopsWaitingAtOnce() async throws {
        let t = SyncTraffic(tick: .milliseconds(5))
        try await t.enterBackground("a")
        let check = Task { await t.enterForeground("a"); await t.leaveForeground("a") }
        try await Task.sleep(for: .milliseconds(30))
        let started = ContinuousClock.now
        check.cancel()
        await check.value
        XCTAssertLessThan(ContinuousClock.now - started, .milliseconds(200), "the cancelled check kept waiting")
        await t.leaveBackground("a")
        let entered = Flag()
        let next = Task { try await t.enterBackground("a"); await entered.set() }
        try await next.value
        let ok = await entered.on
        XCTAssertTrue(ok, "the cancelled check left its count behind and held the backfill")
    }
}
