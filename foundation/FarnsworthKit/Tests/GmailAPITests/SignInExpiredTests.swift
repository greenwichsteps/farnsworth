import XCTest
import Foundation
@testable import GmailAPI

/// A dead Google sign-in must read as "sign in again", and ONLY a dead sign-in may (founder,
/// 2026-09-29). Before this, every refresh failure became `notAuthenticated`: a Testing-mode project's
/// seven-day expiry, a revoked grant and a coffee-shop Wi-Fi drop all looked the same, and sync said
/// only "Could not sync". Driven through the actor's internal transport, answering as Google does.
final class SignInExpiredTests: XCTestCase {
    /// Counts requests, so a test can prove an expired sign-in stops asking Google.
    final class Calls: @unchecked Sendable {
        private let lock = NSLock(); private var n = 0
        func hit() { lock.withLock { n += 1 } }
        var count: Int { lock.withLock { n } }
    }

    private func oauth(status: Int, body: String, calls: Calls = Calls()) async -> GoogleOAuth {
        let o = GoogleOAuth(accountID: "test-\(UUID().uuidString)")
        await o.useForTesting(transport: { request in
            calls.hit()
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
            return (Data(body.utf8), response)
        }, refreshToken: "refresh-token")
        return o
    }

    func testInvalidGrantIsSignInExpiredAndIsNotAskedAgain() async throws {
        let calls = Calls()
        let o = await oauth(status: 400, body: #"{"error":"invalid_grant","error_description":"Token has been expired or revoked."}"#,
                            calls: calls)
        do { _ = try await o.accessTokenSilent(); XCTFail("expected SignInExpired") }
        catch { XCTAssertTrue(SignInExpired.matches(error), "got \(error)") }
        do { _ = try await o.accessTokenSilent(); XCTFail("expected SignInExpired") }
        catch { XCTAssertTrue(SignInExpired.matches(error), "got \(error)") }
        XCTAssertEqual(calls.count, 1, "an expired sign-in must not ask Google again on every sync tick")
    }

    /// Another 400 is not the user's to fix by signing in (a broken client id, say), so it must not
    /// tell them to.
    func testAnotherTokenErrorIsNotSignInExpired() async throws {
        let o = await oauth(status: 400, body: #"{"error":"invalid_client"}"#)
        do { _ = try await o.accessTokenSilent(); XCTFail("expected an error") }
        catch {
            XCTAssertFalse(SignInExpired.matches(error))
            XCTAssertEqual((error as? TokenEndpointError)?.code, "invalid_client")
        }
    }

    /// Review 4-accounts-signin #4: an account on its OWN Google client whose client was deleted or
    /// reset in the Cloud console is the user's to fix (by moving to another client), so it reads as a
    /// sign-in to redo, not Google's raw JSON as a sync failure. Ours stays as above.
    func testAnOwnClientGoogleRefusesReadsAsSignInExpired() async throws {
        let saved = Keychain.stores
        Keychain.stores = (shared: InMemorySecretStore(), login: InMemorySecretStore())
        defer { Keychain.stores = saved }
        for code in ["invalid_client", "deleted_client", "unauthorized_client"] {
            let o = await oauth(status: 401, body: #"{"error":"\#(code)"}"#)
            await o.setOwnClient(OAuthClient(clientId: "1234-own.apps.googleusercontent.com", clientSecret: "GOCSPX-own"))
            do { _ = try await o.accessTokenSilent(); XCTFail("expected an error") }
            catch { XCTAssertTrue(SignInExpired.matches(error), "\(code): got \(error)") }
        }
    }

    /// Google having a bad moment passes on its own: not "sign in again", and asked again next time.
    func testAServerErrorIsNotSignInExpiredAndIsRetried() async throws {
        let calls = Calls()
        let o = await oauth(status: 503, body: "Service Unavailable", calls: calls)
        for _ in 0..<2 {
            do { _ = try await o.accessTokenSilent(); XCTFail("expected an error") }
            catch { XCTAssertFalse(SignInExpired.matches(error)); XCTAssertEqual((error as? TokenEndpointError)?.status, 503) }
        }
        XCTAssertEqual(calls.count, 2)
    }

    func testNoNetworkIsNotSignInExpired() async throws {
        let o = GoogleOAuth(accountID: "test-\(UUID().uuidString)")
        await o.useForTesting(transport: { _ in throw URLError(.notConnectedToInternet) }, refreshToken: "refresh-token")
        do { _ = try await o.accessTokenSilent(); XCTFail("expected an error") }
        catch {
            XCTAssertFalse(SignInExpired.matches(error))
            XCTAssertEqual((error as? URLError)?.code, .notConnectedToInternet)
        }
    }

    func testARefreshThatSucceedsGivesItsToken() async throws {
        let o = await oauth(status: 200, body: #"{"access_token":"fresh","expires_in":3600}"#)
        let token = try await o.accessTokenSilent()
        XCTAssertEqual(token, "fresh")
    }

    func testTheTokenEndpointErrorKeepsGooglesTextWhenTheBodyIsNotJSON() {
        let e = TokenEndpointError(status: 502, body: Data("Bad Gateway".utf8))
        XCTAssertNil(e.code)
        XCTAssertFalse(e.isInvalidGrant)
        XCTAssertEqual(e.errorDescription, "Bad Gateway")
    }

    /// Founder, 2026-12-17 ("Update only"): Google refusing OUR client (suspended, deleted, or an old
    /// build's rotated secret) showed Google's developer JSON, and signing in again cannot fix it.
    func testGoogleRefusingOurClientSaysToUpdate() {
        for code in ["invalid_client", "deleted_client", "unauthorized_client"] {
            let e = TokenEndpointError(status: 401, body: Data(#"{"error":"\#(code)","error_description":"Unauthorized"}"#.utf8))
            XCTAssertEqual(e.errorDescription, "This version of Farnsworth can't sign in. Update it.", code)
        }
        // A person's OWN client refused (a mistyped secret at sign-in) is not fixed by updating Farnsworth.
        let own = TokenEndpointError(status: 401, body: Data(#"{"error":"invalid_client"}"#.utf8), ourClient: false)
        XCTAssertEqual(own.errorDescription, #"{"error":"invalid_client"}"#, "told to update for a client that is not ours")
        let other = TokenEndpointError(status: 400, body: Data(#"{"error":"invalid_request"}"#.utf8))
        XCTAssertEqual(other.errorDescription, #"{"error":"invalid_request"}"#, "other refusals keep Google's text")
    }

    /// The same through a real refresh on our client: the error the sync line shows says to update.
    func testARefreshGoogleRefusesOnOurClientSaysToUpdate() async {
        let o = await oauth(status: 401, body: #"{"error":"invalid_client","error_description":"Unauthorized"}"#)
        do {
            _ = try await o.accessTokenSilent()
            XCTFail("a refused client gave a token")
        } catch {
            XCTAssertFalse(SignInExpired.matches(error), "signing in again cannot fix our client")
            XCTAssertEqual(error.localizedDescription, "This version of Farnsworth can't sign in. Update it.")
        }
    }

    // MARK: launch's "is this account signed in?" (2026-10-15 offline-launch bug)

    /// A launch with no network opened onboarding: the answer was "did a refresh succeed", so a
    /// refresh that could not reach Google read as "no sign-in". The stored sign-in still stands.
    func testNoNetworkStillHasASignIn() async {
        let o = GoogleOAuth(accountID: "test-\(UUID().uuidString)")
        await o.useForTesting(transport: { _ in throw URLError(.notConnectedToInternet) }, refreshToken: "refresh-token")
        let signedIn = await o.hasSignIn()
        XCTAssertTrue(signedIn)
    }

    /// A network that HANGS rather than fails (2026-12-20, live on the mini behind a proxy that never
    /// answers): launch asks this before showing the mailbox, so the window showed a spinner until
    /// URLSession's 60 s timeout, over mail already on disk. The answer may not wait on Google for
    /// long; a sign-in that could not be checked still stands, as offline.
    func testAStalledNetworkAnswersSoonAndStillHasASignIn() async {
        let o = GoogleOAuth(accountID: "test-\(UUID().uuidString)")
        await o.useForTesting(transport: { _ in
            try? await Task.sleep(for: .seconds(20))
            throw URLError(.timedOut)
        }, refreshToken: "refresh-token")
        let clock = ContinuousClock()
        let start = clock.now
        let signedIn = await o.hasSignIn()
        let waited = clock.now - start
        XCTAssertTrue(signedIn)
        XCTAssertLessThan(waited, .seconds(5), "launch waited \(waited) on a stalled token refresh")
    }

    /// The bounded wait still hears Google's refusal when Google answers in time.
    func testAQuickRefusalStillReadsAsNoSignInWithinTheWait() async {
        let o = GoogleOAuth(accountID: "test-\(UUID().uuidString)")
        await o.useForTesting(transport: { request in
            try? await Task.sleep(for: .milliseconds(200))
            let response = HTTPURLResponse(url: request.url!, statusCode: 400, httpVersion: nil, headerFields: nil)!
            return (Data(#"{"error":"invalid_grant"}"#.utf8), response)
        }, refreshToken: "refresh-token")
        let signedIn = await o.hasSignIn()
        XCTAssertFalse(signedIn)
    }

    func testAServerErrorStillHasASignIn() async {
        let signedIn = await oauth(status: 503, body: "Service Unavailable").hasSignIn()
        XCTAssertTrue(signedIn)
    }

    /// Only Google refusing the token means there is no sign-in to use.
    func testAnExpiredSignInHasNoSignIn() async {
        let signedIn = await oauth(status: 400, body: #"{"error":"invalid_grant"}"#).hasSignIn()
        XCTAssertFalse(signedIn)
    }

    func testARefreshThatSucceedsHasASignIn() async {
        let signedIn = await oauth(status: 200, body: #"{"access_token":"fresh","expires_in":3600}"#).hasSignIn()
        XCTAssertTrue(signedIn)
    }
}
