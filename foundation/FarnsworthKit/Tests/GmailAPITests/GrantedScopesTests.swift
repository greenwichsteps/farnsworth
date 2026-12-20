import XCTest
import Foundation
@testable import GmailAPI

/// GRE-383: the scopes Google reports granting are read from every token reply and handed on; a reply
/// without them changes nothing; an incremental request carries Google's two parameters.
final class GrantedScopesTests: XCTestCase {
    final class Seen: @unchecked Sendable {
        private let lock = NSLock(); private var all: [[String]] = []
        func add(_ s: [String]) { lock.withLock { all.append(s) } }
        var values: [[String]] { lock.withLock { all } }
    }

    private func oauth(body: String, seen: Seen) async -> GoogleOAuth {
        let o = GoogleOAuth(accountID: "test-\(UUID().uuidString)")
        await o.useForTesting(transport: { request in
            (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }, refreshToken: "refresh-token")
        await o.observeGrants { seen.add($0) }
        return o
    }

    func testARefreshReplyWithScopeIsRecordedAndObserved() async throws {
        let seen = Seen()
        let o = await oauth(body: #"{"access_token":"a","expires_in":3600,"scope":"https://www.googleapis.com/auth/gmail.modify https://www.googleapis.com/auth/contacts.readonly"}"#, seen: seen)
        _ = try await o.accessTokenSilent()
        let expected = ["https://www.googleapis.com/auth/gmail.modify", "https://www.googleapis.com/auth/contacts.readonly"]
        let last = await o.lastGrantedScopes()
        XCTAssertEqual(last, expected)
        XCTAssertEqual(seen.values, [expected])
    }

    /// Review Focus 1: a missing `scope` must never read as "nothing granted".
    func testARefreshReplyWithoutScopeIsNotObserved() async throws {
        let seen = Seen()
        let o = await oauth(body: #"{"access_token":"a","expires_in":3600}"#, seen: seen)
        _ = try await o.accessTokenSilent()
        let last = await o.lastGrantedScopes()
        XCTAssertNil(last)
        XCTAssertEqual(seen.values, [])
    }

    func testAFirstSignInURLAsksForTheGivenScopesAndTheChooser() throws {
        let url = GoogleOAuth.authorizationURL(clientID: "c", redirect: "http://127.0.0.1:1", scopes: ["s1", "s2"],
                                               challenge: "ch", state: "st", loginHint: nil, incremental: false)
        let q = Dictionary(uniqueKeysWithValues: URLComponents(url: url, resolvingAgainstBaseURL: false)!
            .queryItems!.map { ($0.name, $0.value ?? "") })
        XCTAssertEqual(q["scope"], "s1 s2")
        XCTAssertEqual(q["prompt"], "select_account consent")
        XCTAssertNil(q["include_granted_scopes"])
        XCTAssertNil(q["login_hint"])
        XCTAssertEqual(q["access_type"], "offline")
    }

    func testAnIncrementalURLKeepsTheOldGrantAndNamesTheAccount() throws {
        let url = GoogleOAuth.authorizationURL(clientID: "c", redirect: "http://127.0.0.1:1", scopes: ["s3"],
                                               challenge: "ch", state: "st", loginHint: "a@example.com", incremental: true)
        let q = Dictionary(uniqueKeysWithValues: URLComponents(url: url, resolvingAgainstBaseURL: false)!
            .queryItems!.map { ($0.name, $0.value ?? "") })
        XCTAssertEqual(q["scope"], "s3")
        XCTAssertEqual(q["include_granted_scopes"], "true")
        XCTAssertEqual(q["login_hint"], "a@example.com")
        XCTAssertEqual(q["prompt"], "consent", "no chooser: the account is named")
    }

    func testTheDefaultScopesAreGmailsThreePlusIdentity() {
        XCTAssertEqual(GoogleOAuth.defaultScopes, [
            "https://www.googleapis.com/auth/gmail.modify",
            "https://www.googleapis.com/auth/gmail.compose",
            "https://www.googleapis.com/auth/gmail.settings.basic",
            "openid",
            "https://www.googleapis.com/auth/userinfo.email",
        ])
    }

    /// Review Focus 2: the confirm step (the mailbox check) rejecting the new token must leave the
    /// account exactly as it was. `signIn()` needs a browser, so this pins the shared adoption step
    /// that `reauthorize` and `grantMore` both go through.
    func testARejectedConfirmationAdoptsNothingAndReportsNothing() async throws {
        let seen = Seen()
        let o = await oauth(body: #"{"access_token":"old","expires_in":3600}"#, seen: seen)
        _ = try await o.accessTokenSilent()   // cached token "old", no scope reported
        struct Wrong: Error {}
        let fresh = GoogleOAuth.Tokens(accessToken: "new", refreshToken: "r2", expiry: .distantFuture,
                                       grantedScopes: ["s"])
        do { try await o.adoptIfConfirmed(fresh, since: await o.credentialGeneration()) { _ in throw Wrong() }; XCTFail("expected a throw") } catch {}
        let token = try await o.accessTokenSilent()
        XCTAssertEqual(token, "old")
        XCTAssertEqual(seen.values, [])
        let last = await o.lastGrantedScopes()
        XCTAssertNil(last)
    }

    /// The interactive sign-in of `accessToken()` (first sign-in, Add Account) has not had its mailbox
    /// confirmed, so it must not report a grant; the caller records it after `confirmSignedIn` passes,
    /// from `lastGrantedScopes()`, which therefore must still hold the reply's scopes. No refresh
    /// token in `fresh`, so nothing is written to the real Keychain.
    func testAnUnconfirmedInteractiveSignInReportsNothingButRemembersTheGrant() async throws {
        let seen = Seen()
        let o = await oauth(body: #"{"access_token":"unused","expires_in":3600}"#, seen: seen)
        let fresh = GoogleOAuth.Tokens(accessToken: "new", refreshToken: nil, expiry: .distantFuture,
                                       grantedScopes: ["s1", "s2"])
        try await o.adoptUnconfirmed(fresh, since: await o.credentialGeneration())
        let token = try await o.accessTokenSilent()
        XCTAssertEqual(token, "new", "the tokens are kept")
        XCTAssertEqual(seen.values, [], "nothing reported before the mailbox is confirmed")
        let last = await o.lastGrantedScopes()
        XCTAssertEqual(last, ["s1", "s2"])
    }

    /// The other half: a sign-in that passed the mailbox check does report.
    func testAConfirmedSignInReportsItsGrant() async throws {
        let seen = Seen()
        let o = await oauth(body: #"{"access_token":"unused","expires_in":3600}"#, seen: seen)
        let fresh = GoogleOAuth.Tokens(accessToken: "new", refreshToken: nil, expiry: .distantFuture,
                                       grantedScopes: ["s"])
        try await o.adoptIfConfirmed(fresh, since: await o.credentialGeneration()) { _ in }
        XCTAssertEqual(seen.values, [["s"]])
    }

    /// Review Focus 1's real case: a reply WITH `scope`, then one WITHOUT it, must not erase the
    /// recorded grant or report again. `expires_in` 0 makes the second silent call refresh again.
    func testAReplyWithoutScopeAfterOneWithItKeepsTheGrant() async throws {
        final class Replies: @unchecked Sendable {
            private let lock = NSLock(); private var n = 0
            func next() -> String {
                lock.withLock {
                    n += 1
                    return n == 1 ? #"{"access_token":"a","expires_in":0,"scope":"s1 s2"}"#
                                  : #"{"access_token":"b","expires_in":3600}"#
                }
            }
        }
        let replies = Replies()
        let seen = Seen()
        let o = GoogleOAuth(accountID: "test-\(UUID().uuidString)")
        await o.useForTesting(transport: { request in
            (Data(replies.next().utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }, refreshToken: "refresh-token")
        await o.observeGrants { seen.add($0) }
        let first = try await o.accessTokenSilent()
        let second = try await o.accessTokenSilent()
        XCTAssertEqual([first, second], ["a", "b"], "the second call must have refreshed")
        let last = await o.lastGrantedScopes()
        XCTAssertEqual(last, ["s1", "s2"])
        XCTAssertEqual(seen.values, [["s1", "s2"]])
    }

    // MARK: an account removed while its sign-in or refresh waits (GRE-383 final review)

    /// Connect or Sign In Again still open in the browser when the user removes the account: the
    /// result must be dropped, not written back as the removed account's credentials. The forget runs
    /// inside `confirm`, the await between noting the generation and keeping. No refresh token in
    /// `fresh`, so even a broken guard writes nothing to the real Keychain; it would show as a kept
    /// access token instead.
    func testASignInConfirmedAfterTheAccountWasRemovedKeepsNothing() async throws {
        let seen = Seen()
        let o = await oauth(body: #"{"access_token":"unused","expires_in":3600}"#, seen: seen)
        let since = await o.credentialGeneration()
        let fresh = GoogleOAuth.Tokens(accessToken: "new", refreshToken: nil, expiry: .distantFuture,
                                       grantedScopes: ["s"])
        do {
            try await o.adoptIfConfirmed(fresh, since: since) { _ in await o.forgetCredentials() }
            XCTFail("expected accountRemoved")
        } catch let e as OAuthError { XCTAssertEqual(e, .accountRemoved) }
        let signedIn = await o.hasSignIn()
        XCTAssertFalse(signedIn, "no token kept for a removed account")
        XCTAssertEqual(seen.values, [], "no grant reported for a removed account")
        let last = await o.lastGrantedScopes()
        XCTAssertNil(last)
    }

    /// The same for the first sign-in's path (`accessToken()`), forgotten while the browser was open.
    func testAnUnconfirmedSignInAfterTheAccountWasRemovedKeepsNothing() async throws {
        let seen = Seen()
        let o = await oauth(body: #"{"access_token":"unused","expires_in":3600}"#, seen: seen)
        let since = await o.credentialGeneration()
        await o.forgetCredentials()
        let fresh = GoogleOAuth.Tokens(accessToken: "new", refreshToken: nil, expiry: .distantFuture,
                                       grantedScopes: ["s"])
        do {
            try await o.adoptUnconfirmed(fresh, since: since)
            XCTFail("expected accountRemoved")
        } catch let e as OAuthError { XCTAssertEqual(e, .accountRemoved) }
        let signedIn = await o.hasSignIn()
        XCTAssertFalse(signedIn)
        let last = await o.lastGrantedScopes()
        XCTAssertNil(last)
    }

    /// Holds a token request until the test releases it, so the test can act while it waits.
    final class Gate: @unchecked Sendable {
        private let lock = NSLock()
        private var waiting: CheckedContinuation<Void, Never>?
        private var arrived: CheckedContinuation<Void, Never>?
        private var hasArrived = false
        func wait() async {
            await withCheckedContinuation { c in
                lock.withLock {
                    waiting = c
                    hasArrived = true
                    arrived?.resume(); arrived = nil
                }
            }
        }
        func untilArrived() async {
            await withCheckedContinuation { c in
                let now = lock.withLock { () -> Bool in
                    if hasArrived { return true }
                    arrived = c
                    return false
                }
                if now { c.resume() }
            }
        }
        func release() { lock.withLock { waiting?.resume(); waiting = nil } }
    }

    private func gatedOAuth(body: String, gate: Gate, seen: Seen) async -> GoogleOAuth {
        let o = GoogleOAuth(accountID: "test-\(UUID().uuidString)")
        await o.useForTesting(transport: { request in
            await gate.wait()
            return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }, refreshToken: "refresh-token")
        await o.observeGrants { seen.add($0) }
        return o
    }

    /// A refresh in flight when the account is removed: its reply must not bring a token back or
    /// report a grant (Minor 6 shares the mechanism).
    func testARefreshThatLandsAfterTheAccountWasRemovedKeepsNothing() async throws {
        let seen = Seen(); let gate = Gate()
        let o = await gatedOAuth(body: #"{"access_token":"late","expires_in":3600,"scope":"s1"}"#, gate: gate, seen: seen)
        let refresh = Task { try await o.accessTokenSilent() }
        await gate.untilArrived()
        await o.forgetCredentials()
        gate.release()
        do { _ = try await refresh.value; XCTFail("expected notAuthenticated") }
        catch let e as OAuthError { XCTAssertEqual(e, .notAuthenticated) }
        XCTAssertEqual(seen.values, [], "no grant reported for a removed account")
        let last = await o.lastGrantedScopes()
        XCTAssertNil(last)
    }

    /// A refresh in flight when an interactive sign-in (Connect) keeps a wider grant: the older
    /// refresh must not replace the new token or report its narrower grant after the new one.
    func testARefreshThatLandsAfterANewerSignInKeepsTheNewerOne() async throws {
        let seen = Seen(); let gate = Gate()
        let o = await gatedOAuth(body: #"{"access_token":"stale","expires_in":3600,"scope":"s1"}"#, gate: gate, seen: seen)
        let refresh = Task { try await o.accessTokenSilent() }
        await gate.untilArrived()
        let fresh = GoogleOAuth.Tokens(accessToken: "new", refreshToken: nil, expiry: .distantFuture,
                                       grantedScopes: ["s1", "s2"])
        try await o.adoptIfConfirmed(fresh, since: await o.credentialGeneration()) { _ in }
        gate.release()
        let token = try await refresh.value
        XCTAssertEqual(token, "new")
        XCTAssertEqual(seen.values, [["s1", "s2"]], "the stale grant is not reported over the new one")
        let after = try await o.accessTokenSilent()
        XCTAssertEqual(after, "new")
    }

    /// A refresh in flight when a newer sign-in is kept, then REFUSED by Google (400 `invalid_grant`,
    /// the old refresh token is dead): the refusal is about a token the account no longer uses, so it
    /// must not mark the new sign-in expired. Mutation: drop the `superseded()` check in
    /// `refreshedToken`'s `invalid_grant` branch and this fails.
    func testARefusedRefreshThatLandsAfterANewerSignInDoesNotExpireTheAccount() async throws {
        let seen = Seen(); let gate = Gate()
        let o = GoogleOAuth(accountID: "test-\(UUID().uuidString)")
        await o.useForTesting(transport: { request in
            await gate.wait()
            return (Data(#"{"error":"invalid_grant"}"#.utf8),
                    HTTPURLResponse(url: request.url!, statusCode: 400, httpVersion: nil, headerFields: nil)!)
        }, refreshToken: "refresh-token")
        await o.observeGrants { seen.add($0) }
        let refresh = Task { try await o.accessTokenSilent() }
        await gate.untilArrived()
        let fresh = GoogleOAuth.Tokens(accessToken: "new", refreshToken: nil, expiry: .distantFuture,
                                       grantedScopes: ["s1", "s2"])
        try await o.adoptIfConfirmed(fresh, since: await o.credentialGeneration()) { _ in }
        gate.release()
        let token = try await refresh.value
        XCTAssertEqual(token, "new", "the refused refresh must hand back the newer sign-in's token")
        let signedIn = await o.hasSignIn()
        XCTAssertTrue(signedIn, "a refusal of the old token expired the new sign-in")
        let after = try await o.accessTokenSilent()
        XCTAssertEqual(after, "new")
    }
}
