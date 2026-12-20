import XCTest
@testable import GmailSync
import MailStore

/// One account's failure must never stop the others (GRE-205).
///
/// This is the rule that only matters once a second account exists and one of them has a problem —
/// an expired refresh token, a revoked grant, a network blip on one connection. Until this branch it
/// lived in the app target, where neither suite could reach it.
final class AccountFanOutTests: XCTestCase {
    private struct Boom: Error, LocalizedError {
        var errorDescription: String? { "the token expired" }
    }

    private func twoAccounts() async throws -> MailStore {
        let store = try MailStore()
        try await store.setAccountEmail(id: Account.migratedID, email: "a@example.com")
        try await store.upsertAccount(Account(id: "second", email: "b@example.com", sortIndex: 1))
        return store
    }

    func testEveryAccountRunsEvenWhenAnEarlierOneFails() async throws {
        let store = try await twoAccounts()
        actor Seen { var ids: [String] = []; func add(_ i: String) { ids.append(i) } }
        let seen = Seen()

        let failures = await AccountFanOut(store: store).each { account in
            await seen.add(account.id)
            if account.id == Account.migratedID { throw Boom() }
        }

        let ran = await seen.ids
        XCTAssertEqual(ran, [Account.migratedID, "second"],
                       "the second account was abandoned after the first one failed")
        XCTAssertEqual(failures.count, 1)
        XCTAssertEqual(failures.first?.accountId, Account.migratedID)
    }

    /// The report names the ADDRESS, because an opaque account id means nothing to the person
    /// reading the message.
    func testAFailureCarriesTheAddressAndTheReason() async throws {
        let store = try await twoAccounts()
        let failures = await AccountFanOut(store: store).each { account in
            if account.id == "second" { throw Boom() }
        }
        XCTAssertEqual(failures.map(\.email), ["b@example.com"])
        XCTAssertEqual(failures.map(\.message), ["the token expired"])
    }

    /// GRE-556: an account that could not reach Google says so, decided from the error here as
    /// `needsSignIn` is, and only that account's failure says it.
    func testAFailureSaysWhetherTheMacWasOffline() async throws {
        let store = try await twoAccounts()
        let failures = await AccountFanOut(store: store).each { account in
            if account.id == "second" { throw URLError(.notConnectedToInternet) }
            throw Boom()
        }
        XCTAssertEqual(failures.first { $0.accountId == "second" }?.offline, true)
        XCTAssertEqual(failures.first { $0.accountId == Account.migratedID }?.offline, false)
        XCTAssertEqual(failures.map(\.needsSignIn), [false, false])
    }

    /// **"I could not find out what the accounts are" is not "everything synced".** A `try?` here
    /// turned a store read failure into an empty failure list, which every caller reads as success —
    /// the loudest possible symptom (nothing synced at all) reported as the quietest. It is the same
    /// swallow this type's own rationale objects to, one layer down.
    func testFailingToReadTheAccountListIsReportedRatherThanSwallowed() async throws {
        let failures = await AccountFanOut(accounts: { throw Boom() }).each { _ in
            XCTFail("the body must not run when the account list could not be read")
        }
        XCTAssertEqual(failures.count, 1, "nothing synced, and nothing was reported")
        XCTAssertNil(failures.first?.accountId, "there is no one account to blame for this")
        XCTAssertTrue(failures.first?.message.contains("list of accounts") == true,
                      "the message does not say what went wrong: \(failures.first?.message ?? "")")
    }

    /// `collect` exists ONLY to carry results across the account boundary — the flusher reports which
    /// changes Gmail refused (GRE-415), and dropping them means a permanently rejected triage
    /// silently reverts with nothing said. Nothing referenced it until a review mutated
    /// `results.append` to `_ =` and watched all 209 tests pass.
    func testCollectCarriesResultsFromEveryAccount() async throws {
        let store = try await twoAccounts()
        let (results, failures) = await AccountFanOut(store: store).collect { account in
            ["from-\(account.id)"]
        }
        XCTAssertEqual(results.sorted(), ["from-\(Account.migratedID)", "from-second"].sorted())
        XCTAssertTrue(failures.isEmpty)
    }

    /// And results produced BEFORE a failing account survive it, or one bad token would discard work
    /// that already succeeded.
    func testResultsSurviveALaterAccountFailing() async throws {
        let store = try await twoAccounts()
        let (results, failures) = await AccountFanOut(store: store).collect { account -> [String] in
            if account.id == "second" { throw Boom() }
            return ["from-\(account.id)"]
        }
        XCTAssertEqual(results, ["from-\(Account.migratedID)"],
                       "the earlier account's results were discarded when a later one failed")
        XCTAssertEqual(failures.map(\.accountId), ["second"])
    }

    func testNothingFailingReportsNothing() async throws {
        let store = try await twoAccounts()
        let failures = await AccountFanOut(store: store).each { _ in }
        XCTAssertTrue(failures.isEmpty)
    }

    /// Sequential, so the write order is predictable and only one engine's metadata is in memory at
    /// a time. Concurrency here would serialise on SQLite's single writer anyway.
    func testAccountsRunOneAtATime() async throws {
        let store = try await twoAccounts()
        actor Overlap {
            private var inFlight = 0
            private(set) var sawOverlap = false
            func enter() { inFlight += 1; if inFlight > 1 { sawOverlap = true } }
            func leave() { inFlight -= 1 }
        }
        let overlap = Overlap()
        _ = await AccountFanOut(store: store).each { _ in
            await overlap.enter()
            try? await Task.sleep(for: .milliseconds(20))
            await overlap.leave()
        }
        let sawOverlap = await overlap.sawOverlap
        XCTAssertFalse(sawOverlap, "two accounts synced concurrently")
    }
}
