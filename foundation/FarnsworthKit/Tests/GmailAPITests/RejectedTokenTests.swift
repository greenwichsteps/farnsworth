import XCTest
@testable import GmailAPI

/// Review 4-accounts-signin #4, scenario B: a token revoked at myaccount.google.com is refused by
/// Gmail (401) while it still looks unexpired here. The request refreshes once and tries again, so a
/// revoked grant reads as "sign in again" (the refresh's `invalid_grant`) at once, and a token that
/// merely went stale early just works, instead of an hour of generic sync failures.
final class RejectedTokenTests: XCTestCase {
    private final class Stub: URLProtocol {
        nonisolated(unsafe) static var tokensSeen: [String] = []
        override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "gmail.googleapis.com" }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() {
            let token = request.value(forHTTPHeaderField: "Authorization") ?? ""
            Stub.tokensSeen.append(token)
            let ok = token == "Bearer fresh"
            let body = ok ? #"{"emailAddress":"a@x.com","historyId":"7"}"# : #"{"error":{"code":401}}"#
            let resp = HTTPURLResponse(url: request.url!, statusCode: ok ? 200 : 401, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
        override func stopLoading() {}
    }

    private actor Token: GmailTokenProvider {
        var refreshes = 0
        func accessToken() async throws -> String { refreshes == 0 ? "stale" : "fresh" }
        func accessTokenAfterRejection() async throws -> String { refreshes += 1; return "fresh" }
    }

    override func setUp() { Stub.tokensSeen = []; URLProtocol.registerClass(Stub.self) }
    override func tearDown() { URLProtocol.unregisterClass(Stub.self) }

    func testA401RefreshesOnceAndRetries() async throws {
        let token = Token()
        let api = LiveGmailAPI(tokenProvider: token, account: "a", traffic: SyncTraffic())
        let history = try await api.profileHistoryId()
        XCTAssertEqual(history, "7")
        XCTAssertEqual(Stub.tokensSeen, ["Bearer stale", "Bearer fresh"])
        let refreshes = await token.refreshes
        XCTAssertEqual(refreshes, 1)
    }

    /// Still refused after a fresh token: reported as Gmail's 401, once, not retried in a loop.
    func testA401AfterAFreshTokenIsReported() async throws {
        struct Always: GmailTokenProvider { func accessToken() async throws -> String { "stale" } }
        let api = LiveGmailAPI(tokenProvider: Always(), account: "a", traffic: SyncTraffic())
        do { _ = try await api.profileHistoryId(); XCTFail("expected a 401") }
        catch GmailError.http(let status, _) { XCTAssertEqual(status, 401) }
        XCTAssertEqual(Stub.tokensSeen.count, 2)
    }
}
