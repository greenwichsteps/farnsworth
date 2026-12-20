import XCTest
import Foundation
@testable import GmailAPI

/// The push relay wants proof that the app owns an address: a Google ID token, which Google issues
/// only when sign-in asked for `openid` and `email` (GRE-284). Driven through the actor's internal
/// transport, answering as Google does.
final class GoogleOAuthIDTokenTests: XCTestCase {
    final class Calls: @unchecked Sendable {
        private let lock = NSLock(); private var n = 0
        func hit() { lock.withLock { n += 1 } }
        var count: Int { lock.withLock { n } }
    }

    /// A JWT shaped like Google's: header, payload carrying `exp`, a signature nobody checks here.
    private static func jwt(exp: Date, padded: Bool = false) -> String {
        func b64(_ s: String) -> String {
            var out = Data(s.utf8).base64EncodedString()
                .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            if !padded { out = out.replacingOccurrences(of: "=", with: "") }
            return out
        }
        return [b64(#"{"alg":"RS256"}"#), b64(#"{"email":"a@example.com","exp":\#(Int(exp.timeIntervalSince1970)),"pad":"??>>"}"#), "sig"]
            .joined(separator: ".")
    }

    private static func reply(idToken: String?) -> String {
        let id = idToken.map { #","id_token":"\#($0)""# } ?? ""
        return #"{"access_token":"at","expires_in":3600\#(id)}"#
    }

    private func oauth(_ bodies: @escaping @Sendable (Int) -> (Int, String), calls: Calls = Calls()) async -> GoogleOAuth {
        let o = GoogleOAuth(accountID: "test-\(UUID().uuidString)")
        await o.useForTesting(transport: { request in
            calls.hit()
            let (status, body) = bodies(calls.count)
            return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
        }, refreshToken: "refresh-token")
        return o
    }

    func testARefreshReplyIDTokenIsReturned() async throws {
        let token = Self.jwt(exp: Date().addingTimeInterval(3600))
        let o = await oauth({ _ in (200, Self.reply(idToken: token)) })
        let got = try await o.idToken()
        XCTAssertEqual(got, token)
    }

    func testASecondCallWithinItsLifeMakesNoRequest() async throws {
        let calls = Calls()
        let token = Self.jwt(exp: Date().addingTimeInterval(3600))
        let o = await oauth({ _ in (200, Self.reply(idToken: token)) }, calls: calls)
        _ = try await o.idToken()
        let again = try await o.idToken()
        XCTAssertEqual(again, token)
        XCTAssertEqual(calls.count, 1)
    }

    func testPaddedBase64PayloadAlsoDecodes() async throws {
        let calls = Calls()
        let token = Self.jwt(exp: Date().addingTimeInterval(3600), padded: true)
        let o = await oauth({ _ in (200, Self.reply(idToken: token)) }, calls: calls)
        _ = try await o.idToken(); _ = try await o.idToken()
        XCTAssertEqual(calls.count, 1, "a padded payload still reads as live")
    }

    func testATokenFourMinutesFromExpiryIsRefreshed() async throws {
        let calls = Calls()
        let stale = Self.jwt(exp: Date().addingTimeInterval(4 * 60))
        let fresh = Self.jwt(exp: Date().addingTimeInterval(3600))
        let o = await oauth({ n in (200, Self.reply(idToken: n == 1 ? stale : fresh)) }, calls: calls)
        let first = try await o.idToken()
        XCTAssertEqual(first, stale)
        let second = try await o.idToken()
        XCTAssertEqual(second, fresh)
        XCTAssertEqual(calls.count, 2)
    }

    func testAnUndecodablePayloadCountsAsExpired() async throws {
        let calls = Calls()
        let fresh = Self.jwt(exp: Date().addingTimeInterval(3600))
        let o = await oauth({ n in (200, Self.reply(idToken: n == 1 ? "not.a-jwt.x" : fresh)) }, calls: calls)
        _ = try await o.idToken()
        let second = try await o.idToken()
        XCTAssertEqual(second, fresh)
        XCTAssertEqual(calls.count, 2)
    }

    func testAReplyWithoutAnIDTokenThrowsNoIDToken() async throws {
        let o = await oauth({ _ in (200, Self.reply(idToken: nil)) })
        do { _ = try await o.idToken(); XCTFail("expected NoIDToken") }
        catch { XCTAssertTrue(error is GoogleOAuth.NoIDToken, "got \(error)") }
    }

    func testInvalidGrantIsSignInExpired() async throws {
        let o = await oauth({ _ in (400, #"{"error":"invalid_grant"}"#) })
        do { _ = try await o.idToken(); XCTFail("expected SignInExpired") }
        catch { XCTAssertTrue(SignInExpired.matches(error), "got \(error)") }
    }

    /// An interactive sign-in's reply carries `id_token` too, and `idToken()` serves it without asking.
    func testAnInteractiveSignInsIDTokenIsKept() async throws {
        let calls = Calls()
        let o = await oauth({ _ in (200, Self.reply(idToken: nil)) }, calls: calls)
        let token = Self.jwt(exp: Date().addingTimeInterval(3600))
        let t = GoogleOAuth.Tokens(accessToken: "new", refreshToken: "r2", expiry: .distantFuture, idToken: token)
        try await o.adoptUnconfirmed(t, since: await o.credentialGeneration())
        let got = try await o.idToken()
        XCTAssertEqual(got, token)
        XCTAssertEqual(calls.count, 0)
    }

    /// A refresh that started before the account was forgotten keeps nothing, its ID token included.
    /// The transport signals when the refresh has reached it, so the forget provably lands mid-flight.
    func testARefreshOverTakenByAForgetKeepsNoIDToken() async throws {
        let token = Self.jwt(exp: Date().addingTimeInterval(3600))
        let gate = AsyncStream<Void>.makeStream()
        let entered = AsyncStream<Void>.makeStream()
        let calls = Calls()
        let o = GoogleOAuth(accountID: "test-\(UUID().uuidString)")
        await o.useForTesting(transport: { request in
            calls.hit()
            entered.continuation.yield()
            var it = gate.stream.makeAsyncIterator(); _ = await it.next()
            return (Data(Self.reply(idToken: token).utf8),
                    HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }, refreshToken: "refresh-token")
        let pending = Task { () -> Error? in
            do { _ = try await o.idToken(); return nil } catch { return error }
        }
        var enteredIt = entered.stream.makeAsyncIterator()
        _ = await enteredIt.next()   // the refresh is now waiting inside the transport
        await o.forgetCredentials()
        gate.continuation.yield()
        let failure = await pending.value
        XCTAssertEqual(failure as? OAuthError, .notAuthenticated,
                       "a refresh that began before the forget must not hand out its token")
        // Nothing was cached: a later call has no refresh token, so it fails without asking Google.
        do { _ = try await o.idToken(); XCTFail("expected a throw") }
        catch { XCTAssertEqual(error as? OAuthError, .notAuthenticated) }
        XCTAssertEqual(calls.count, 1)
    }
}
