import XCTest
@testable import FarnsworthUI

/// Compose opened in 1.7-2.4 s, all of it waiting on Gmail's send-as list (founder, live 2026-09-30).
/// `CachedSendAs` answers from memory after the first read and refreshes behind it.
final class CachedSendAsTests: XCTestCase {
    private actor Counting: SendAsListing {
        var calls: [String] = []
        var answer: [String: [SendAsIdentity]] = [:]
        var fails = false
        var delay: Duration = .zero
        func set(_ id: String, _ list: [SendAsIdentity]) { answer[id] = list }
        func setFails(_ f: Bool) { fails = f }
        func setDelay(_ d: Duration) { delay = d }
        func addresses(accountId: String) async throws -> [SendAsIdentity] {
            calls.append(accountId)
            if delay > .zero { try? await Task.sleep(for: delay) }
            if fails { throw URLError(.notConnectedToInternet) }
            return answer[accountId] ?? []
        }
    }

    private let a = [SendAsIdentity(email: "a@x.com", signatureHTML: "<p>A</p>", isPrimary: true)]
    private let a2 = [SendAsIdentity(email: "a@x.com", signatureHTML: "<p>A2</p>", isPrimary: true)]

    private func settle() async { for _ in 0..<50 { await Task.yield() }; try? await Task.sleep(for: .milliseconds(20)) }

    func testTheSecondReadIsAnsweredFromMemoryAndRefreshedBehind() async throws {
        let base = Counting(); await base.set("acct", a)
        let cached = CachedSendAs(base)

        let first = try await cached.addresses(accountId: "acct")
        await base.set("acct", a2)          // the signature changed in Gmail
        let second = try await cached.addresses(accountId: "acct")
        await settle()
        let third = try await cached.addresses(accountId: "acct")

        XCTAssertEqual(first, a)
        XCTAssertEqual(second, a, "the second read waits for nothing: it is the cached answer")
        XCTAssertEqual(third, a2, "the refresh behind the second read is what the third one sees")
    }

    func testAFailedReadIsNotRememberedAndSaysSo() async throws {
        let base = Counting(); await base.setFails(true)
        let cached = CachedSendAs(base)

        do { _ = try await cached.addresses(accountId: "acct"); XCTFail("a failure was swallowed") } catch {}
        await base.setFails(false); await base.set("acct", a)
        let next = try await cached.addresses(accountId: "acct")

        XCTAssertEqual(next, a)
    }

    func testAFailedRefreshKeepsTheCachedAnswer() async throws {
        let base = Counting(); await base.set("acct", a)
        let cached = CachedSendAs(base)
        _ = try await cached.addresses(accountId: "acct")
        await base.setFails(true)

        _ = try await cached.addresses(accountId: "acct")   // kicks a refresh that fails
        await settle()
        let after = try await cached.addresses(accountId: "acct")

        XCTAssertEqual(after, a)
    }

    func testAccountsAreKeptApart() async throws {
        let base = Counting(); await base.set("one", a); await base.set("two", [])
        let cached = CachedSendAs(base)
        _ = try await cached.addresses(accountId: "one")
        let two = try await cached.addresses(accountId: "two")
        XCTAssertEqual(two, [])
    }

    func testWarmingFillsTheCacheSoComposeWaitsForNothing() async throws {
        let base = Counting(); await base.set("one", a); await base.set("two", a2)
        let cached = CachedSendAs(base)

        await cached.warm(accountIds: ["one", "two"])
        await base.setDelay(.seconds(5))   // the network got slow: a cached read must not notice
        let started = ContinuousClock.now
        let one = try await cached.addresses(accountId: "one")
        let two = try await cached.addresses(accountId: "two")

        XCTAssertEqual(one, a); XCTAssertEqual(two, a2)
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(1))
    }

    /// Two compose windows opening together on a cold cache make ONE request, not two.
    func testConcurrentColdReadsShareOneRequest() async throws {
        let base = Counting(); await base.set("acct", a); await base.setDelay(.milliseconds(100))
        let cached = CachedSendAs(base)

        async let x = cached.addresses(accountId: "acct")
        async let y = cached.addresses(accountId: "acct")
        let (rx, ry) = try await (x, y)

        XCTAssertEqual(rx, a); XCTAssertEqual(ry, a)
        let calls = await base.calls
        XCTAssertEqual(calls, ["acct"])
    }

    /// Settings > Signatures reads FRESH (deferred review gap, 2026-10-02): a signature just changed on
    /// Gmail's website shows there at once, and the fresh answer becomes the cached one.
    func testAFreshReadSkipsTheCacheAndUpdatesIt() async throws {
        let base = Counting(); await base.set("acct", a)
        let cached = CachedSendAs(base)
        _ = try await cached.addresses(accountId: "acct")
        await settle()
        await base.set("acct", a2)

        let fresh = try await cached.freshAddresses(accountId: "acct")
        let next = try await cached.addresses(accountId: "acct")

        XCTAssertEqual(fresh, a2, "the fresh read returned the cached signature")
        XCTAssertEqual(next, a2)
    }

    /// An account added mid-session is read straight away; ones already held are not read again.
    func testWarmingMissingAccountsReadsOnlyTheNewOne() async throws {
        let base = Counting(); await base.set("one", a); await base.set("two", a2)
        let cached = CachedSendAs(base)
        await cached.warm(accountIds: ["one"])

        await cached.warmMissing(accountIds: ["one", "two"])

        let calls = await base.calls
        XCTAssertEqual(calls, ["one", "two"])
    }

    func testAPlainListingsFreshReadIsItsNormalRead() async throws {
        let fresh = try await NoSendAs().freshAddresses(accountId: "x")
        XCTAssertEqual(fresh, [])
    }
}
