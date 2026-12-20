import XCTest
@testable import GmailAPI

/// Correctness review L2 (2026-11-11): a request that is not the backfill's holds its account's place
/// ahead of the backfill, and the new-mail check waits behind it, so it may not wait out minutes of
/// Gmail's "Retry after". Past `foregroundRetryBudget` it fails, and the next check tries again.
final class RetryBudgetTests: XCTestCase {
    private final class Stub: URLProtocol {
        nonisolated(unsafe) static var requests = 0
        nonisolated(unsafe) static var retryAfterSeconds: Double = 90
        override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "gmail.googleapis.com" }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() {
            Stub.requests += 1
            let when = ISO8601DateFormatter.string(from: Date().addingTimeInterval(Stub.retryAfterSeconds),
                                                   timeZone: TimeZone(identifier: "UTC")!,
                                                   formatOptions: [.withInternetDateTime])
            let body = #"{"error":{"code":429,"message":"User-rate limit exceeded.  Retry after \#(when)"}}"#
            let resp = HTTPURLResponse(url: request.url!, statusCode: 429, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
        override func stopLoading() {}
    }
    private struct Token: GmailTokenProvider { func accessToken() async throws -> String { "t" } }

    override func setUp() { Stub.requests = 0; URLProtocol.registerClass(Stub.self) }
    override func tearDown() { URLProtocol.unregisterClass(Stub.self) }

    func testARequestForTheUserDoesNotWaitOutALongRetryAfter() async throws {
        let api = LiveGmailAPI(tokenProvider: Token(), account: "a", traffic: SyncTraffic())
        let started = Date()
        do { _ = try await api.profileHistoryId(); XCTFail("a refused request succeeded") }
        catch GmailError.http(let status, _) { XCTAssertEqual(status, 429) }
        XCTAssertEqual(Stub.requests, 1, "it waited to retry past the budget")
        XCTAssertLessThan(Date().timeIntervalSince(started), 10)
    }

    /// The notification extension has about 30 seconds in all, so it gives its client a budget far
    /// below the app's 60: a "Retry after" of 20 seconds fails at once instead of waiting it out.
    func testACallerSetBudgetIsHonored() async throws {
        Stub.retryAfterSeconds = 20
        defer { Stub.retryAfterSeconds = 90 }
        let api = LiveGmailAPI(tokenProvider: Token(), account: "a", traffic: SyncTraffic(), retryBudget: 5)
        let started = Date()
        do { _ = try await api.profileHistoryId(); XCTFail("a refused request succeeded") }
        catch GmailError.http(let status, _) { XCTAssertEqual(status, 429) }
        XCTAssertEqual(Stub.requests, 1, "it waited to retry past the caller's budget")
        XCTAssertLessThan(Date().timeIntervalSince(started), 10)
    }
}
