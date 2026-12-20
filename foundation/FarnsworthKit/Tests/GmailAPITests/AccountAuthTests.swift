import XCTest
@testable import GmailAPI

/// One OAuth identity per account (GRE-205). These assert identity, not behaviour: constructing a
/// `GoogleOAuth` touches neither the network nor the Keychain.
///
/// **Never let a test's account id equal its registry's legacy id.** `forget` reaches the real login
/// Keychain, which this process shares with the running app, and the trap is sharper than "do not use
/// a real id": `AccountAuth(legacyAccountID: X).forget(accountID: X)` resolves to the grandfathered
/// entry `refresh_token_compose` for ANY X, so an invented id is no protection if it is also the
/// legacy one. Every `forget` below names an id that is not its registry's legacy id, which is what
/// keeps it off the founder's own token.
final class AccountAuthTests: XCTestCase {
    func testAnAccountAlwaysGetsTheSameProvider() async {
        let auth = AccountAuth()
        let first = await auth.oauth(for: "acct-2")
        let second = await auth.oauth(for: "acct-2")
        XCTAssertTrue(first === second,
                      "two providers for one account mean two live access tokens for one mailbox")
    }

    func testTwoAccountsNeverShareAProvider() async {
        let auth = AccountAuth()
        let a = await auth.oauth(for: "acct-2")
        let b = await auth.oauth(for: "acct-3")
        XCTAssertFalse(a === b)
        XCTAssertEqual(a.accountID, "acct-2")
        XCTAssertEqual(b.accountID, "acct-3")
    }

    /// The registry is the only place that knows which account predates multi-account, so a caller
    /// cannot get it wrong — and getting it wrong hides the token already on the founder's machine.
    func testTheRegistryGrandfathersTheFirstAccountWithoutBeingAsked() async {
        // A legacy id that is NOT the default, so this fails if the registry stops passing it through
        // rather than passing when the two happen to agree.
        let auth = AccountAuth(legacyAccountID: "the-first-one")
        let first = await auth.oauth(for: "the-first-one")
        XCTAssertEqual(first.keychainAccount, "refresh_token_compose")
        let second = await auth.oauth(for: "acct-2")
        XCTAssertEqual(second.keychainAccount, "refresh_token_account_acct-2")
    }

    /// Forgetting must drop the INSTANCE as well as the Keychain entry, or a removed account keeps a
    /// live access token until it expires on its own.
    func testForgettingAnAccountReplacesItsProvider() async {
        let auth = AccountAuth()
        let before = await auth.oauth(for: "acct-2")
        await auth.forget(accountID: "acct-2")
        let after = await auth.oauth(for: "acct-2")
        XCTAssertFalse(before === after)
    }

    /// Review Focus 4: a grant is filed under the account whose token reported it, never another.
    func testAGrantIsReportedUnderItsOwnAccountOnly() async throws {
        final class Seen: @unchecked Sendable {
            private let lock = NSLock(); private var all: [String] = []
            func add(_ id: String) { lock.withLock { all.append(id) } }
            var ids: [String] { lock.withLock { all } }
        }
        let seen = Seen()
        let auth = AccountAuth()
        await auth.observeGrants { id, _ in seen.add(id) }
        let a = await auth.oauth(for: "acct-a")
        _ = await auth.oauth(for: "acct-b")
        await a.useForTesting(transport: { request in
            (Data(#"{"access_token":"t","expires_in":3600,"scope":"s"}"#.utf8),
             HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }, refreshToken: "r")
        _ = try await a.accessTokenSilent()
        XCTAssertEqual(seen.ids, ["acct-a"])
    }

    /// The same, for providers that existed before the observer arrived (the app makes some at launch).
    func testAProviderMadeBeforeTheObserverReportsUnderItsOwnAccount() async throws {
        final class Seen: @unchecked Sendable {
            private let lock = NSLock(); private var all: [String] = []
            func add(_ id: String) { lock.withLock { all.append(id) } }
            var ids: [String] { lock.withLock { all } }
        }
        let seen = Seen()
        let auth = AccountAuth()
        _ = await auth.oauth(for: "acct-a")
        let b = await auth.oauth(for: "acct-b")
        await auth.observeGrants { id, _ in seen.add(id) }
        await b.useForTesting(transport: { request in
            (Data(#"{"access_token":"t","expires_in":3600,"scope":"s"}"#.utf8),
             HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }, refreshToken: "r")
        _ = try await b.accessTokenSilent()
        XCTAssertEqual(seen.ids, ["acct-b"])
    }
}
