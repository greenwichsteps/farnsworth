import XCTest
@testable import FarnsworthUI

/// GRE-574: the RFC 8058 one-click POST, against a `URLProtocol` stub. Nothing here reaches the network:
/// the session's protocol list is the stub alone.
final class OneClickUnsubscribeTests: XCTestCase {
    /// Answers every request from `StubProtocol.respond` and records what it was asked.
    final class StubProtocol: URLProtocol, @unchecked Sendable {
        struct Seen: Sendable { let url: URL?; let method: String?; let headers: [String: String]; let body: Data }
        enum Reply: Sendable { case status(Int, location: String?), fail }
        private static let lock = NSLock()
        nonisolated(unsafe) private static var _seen: [Seen] = []
        nonisolated(unsafe) private static var _reply: Reply = .status(200, location: nil)
        static var seen: [Seen] { lock.withLock { _seen } }
        static func reset(_ reply: Reply) { lock.withLock { _seen = []; _reply = reply } }

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            var body = request.httpBody ?? Data()
            if body.isEmpty, let stream = request.httpBodyStream {
                stream.open(); defer { stream.close() }
                var buf = [UInt8](repeating: 0, count: 1024)
                while stream.hasBytesAvailable {
                    let n = stream.read(&buf, maxLength: buf.count)
                    if n <= 0 { break }
                    body.append(buf, count: n)
                }
            }
            let seen = Seen(url: request.url, method: request.httpMethod,
                            headers: request.allHTTPHeaderFields ?? [:], body: body)
            let reply = Self.lock.withLock { () -> Reply in Self._seen.append(seen); return Self._reply }
            switch reply {
            case .fail:
                client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            case .status(let code, let location):
                let headers = location.map { ["Location": $0] } ?? [:]
                let response = HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: "HTTP/1.1",
                                               headerFields: headers)!
                if let location, let to = URL(string: location) {
                    client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: to), redirectResponse: response)
                }
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: Data())
                client?.urlProtocolDidFinishLoading(self)
            }
        }
        override func stopLoading() {}
    }

    private let url = URL(string: "https://list.example/u?t=abc")!
    private func poster() -> LiveOneClickUnsubscriber { LiveOneClickUnsubscriber(protocolClasses: [StubProtocol.self]) }

    func testItPostsExactlyTheOneClickBody() async {
        StubProtocol.reset(.status(200, location: nil))
        let result = await poster().post(url)
        XCTAssertEqual(result, .done)
        let seen = StubProtocol.seen
        XCTAssertEqual(seen.count, 1)
        XCTAssertEqual(seen.first?.url, url)
        XCTAssertEqual(seen.first?.method, "POST")
        XCTAssertEqual(seen.first.map { String(decoding: $0.body, as: UTF8.self) }, "List-Unsubscribe=One-Click")
        XCTAssertEqual(seen.first?.headers["Content-Type"], "application/x-www-form-urlencoded")
        // Review M7: a fixed, generic User-Agent, never CFNetwork's (app name, build, OS version).
        XCTAssertEqual(seen.first?.headers["User-Agent"], "Mozilla/5.0")
    }

    /// No cookies go with it. A stub cannot see a Cookie header (it is added below `URLProtocol`; a
    /// version of this test that set a shared cookie passed with cookies switched ON), so this pins the
    /// request's flag and `testTheSessionKeepsNothingAndGivesUp` pins the session's.
    func testTheRequestRefusesCookies() {
        XCTAssertFalse(LiveOneClickUnsubscriber.request(url).httpShouldHandleCookies)
    }

    func testAnyTwoHundredIsDone() async {
        StubProtocol.reset(.status(202, location: nil))
        let result = await poster().post(url)
        XCTAssertEqual(result, .done)
    }

    func testAServerErrorIsRefused() async {
        StubProtocol.reset(.status(500, location: nil))
        let result = await poster().post(url)
        XCTAssertEqual(result, .refused(status: 500))
    }

    /// RFC 8058: the sender MUST NOT redirect. A redirect is a refusal, and its target is never asked.
    func testARedirectIsNotFollowed() async {
        StubProtocol.reset(.status(302, location: "http://elsewhere.example/landing"))
        let result = await poster().post(url)
        XCTAssertEqual(result, .refused(status: 302))
        XCTAssertEqual(StubProtocol.seen.map(\.url), [url], "the redirect was followed")
    }

    func testANetworkFailureIsUnreachable() async {
        StubProtocol.reset(.fail)
        let result = await poster().post(url)
        XCTAssertEqual(result, .unreachable)
    }

    /// Checked at the call too, not only by the parser: nothing but https is ever requested.
    func testAnythingButHTTPSIsNeverRequested() async {
        StubProtocol.reset(.status(200, location: nil))
        for bad in ["http://list.example/u", "javascript:alert(1)", "https:///u"] {
            let result = await poster().post(URL(string: bad)!)
            XCTAssertEqual(result, .notAllowed, bad)
        }
        XCTAssertTrue(StubProtocol.seen.isEmpty)
    }

    func testTheSessionKeepsNothingAndGivesUp() {
        let c = LiveOneClickUnsubscriber.configuration(protocolClasses: nil)
        XCTAssertFalse(c.httpShouldSetCookies)
        XCTAssertEqual(c.httpCookieAcceptPolicy, .never)
        XCTAssertNil(c.httpCookieStorage)
        XCTAssertNil(c.urlCache)
        XCTAssertNil(c.urlCredentialStorage)
        XCTAssertEqual(c.timeoutIntervalForRequest, 15)
        XCTAssertEqual(c.timeoutIntervalForResource, 30)
        XCTAssertFalse(c.waitsForConnectivity)
    }
}
