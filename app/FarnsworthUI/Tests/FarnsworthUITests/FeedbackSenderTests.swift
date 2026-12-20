import XCTest
@testable import FarnsworthUI

/// GRE-580: what the app sends to the feedback endpoint, and how it reads the answer. A `URLProtocol`
/// stub stands in for the Worker, so nothing leaves the machine.
final class FeedbackSenderTests: XCTestCase {
    private final class Stub: URLProtocol, @unchecked Sendable {
        nonisolated(unsafe) static var status = 200
        nonisolated(unsafe) static var error: URLError?
        nonisolated(unsafe) static var captured: URLRequest?
        nonisolated(unsafe) static var body: Data?
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() {
            Stub.captured = request
            Stub.body = request.httpBody ?? request.httpBodyStream.map(Self.read)
            if let error = Stub.error {
                client?.urlProtocol(self, didFailWithError: error)
                return
            }
            let resp = HTTPURLResponse(url: request.url!, statusCode: Stub.status, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data("{}".utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
        override func stopLoading() {}
        static func read(_ stream: InputStream) -> Data {
            stream.open(); defer { stream.close() }
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let n = stream.read(&buffer, maxLength: buffer.count)
                if n <= 0 { break }
                data.append(buffer, count: n)
            }
            return data
        }
    }

    private func sender() -> HTTPFeedbackSender {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [Stub.self]
        return HTTPFeedbackSender(url: URL(string: "https://example.test/api/feedback")!,
                                  session: URLSession(configuration: config))
    }

    override func setUp() {
        Stub.status = 200; Stub.error = nil; Stub.captured = nil; Stub.body = nil
    }

    private func report(contact: String? = nil, logs: String? = nil,
                        screenshot: FeedbackReport.Screenshot? = nil) -> FeedbackReport {
        FeedbackReport(reportId: "0b6c7d8e-1f2a-4b3c-8d4e-5f6a7b8c9d0e",
                       token: "3f2a9c1e-6b7d-4e8f-9a0b-1c2d3e4f5a6b", what: "It jumped.", expected: "",
                       contact: contact, appVersion: "0.1.0", appBuild: "7",
                       macOS: "Version 15.6 (Build 24G84)", accounts: 2, logs: logs, screenshot: screenshot)
    }

    func testItPostsJSONWithExactlyTheListedKeys() async throws {
        let result = await sender().send(report())
        XCTAssertEqual(result, .sent)
        let request = try XCTUnwrap(Stub.captured)
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.url?.absoluteString, "https://example.test/api/feedback")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(Stub.body)) as? [String: Any])
        // Absent optionals are absent, not null: the Worker refuses a null contact.
        XCTAssertEqual(Set(json.keys), ["reportId", "token", "what", "expected", "appVersion", "appBuild", "macOS",
                                        "accounts"])
        XCTAssertEqual(json["accounts"] as? Int, 2)
        XCTAssertEqual(json["macOS"] as? String, "Version 15.6 (Build 24G84)")
    }

    func testTheOptionalPartsGoWhenGiven() async throws {
        let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 1])
        _ = await sender().send(report(contact: "t@example.com", logs: "a/b line",
                                       screenshot: .init(type: .png, data: png)))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(Stub.body)) as? [String: Any])
        XCTAssertEqual(json["contact"] as? String, "t@example.com")
        XCTAssertEqual(json["logs"] as? String, "a/b line")
        let shot = try XCTUnwrap(json["screenshot"] as? [String: String])
        XCTAssertEqual(shot["type"], "image/png")
        XCTAssertEqual(shot["data"], png.base64EncodedString())
    }

    func testStatusesMapToResults() async {
        for (status, expected) in [(200, FeedbackSendResult.sent), (429, .rateLimited), (500, .failed),
                                   (400, .failed), (413, .failed)] {
            Stub.status = status
            let result = await sender().send(report())
            XCTAssertEqual(result, expected, "\(status)")
        }
    }

    func testNoConnectionIsOffline() async {
        for code in [URLError.Code.notConnectedToInternet, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed] {
            Stub.error = URLError(code)
            let result = await sender().send(report())
            XCTAssertEqual(result, .offline, "\(code)")
        }
        // Review M7: the request may have arrived, which is not "offline".
        for code in [URLError.Code.timedOut, .networkConnectionLost] {
            Stub.error = URLError(code)
            let result = await sender().send(report())
            XCTAssertEqual(result, .unconfirmed, "\(code)")
        }
        Stub.error = URLError(.badServerResponse)
        let other = await sender().send(report())
        XCTAssertEqual(other, .failed)
    }

    func testTheEndpointIsTheSitesFeedbackRoute() {
        XCTAssertEqual(FeedbackEndpoint.url.absoluteString, "https://farnsworthsteps.com/api/feedback")
    }

    func testTheInstallTokenIsARandomUUIDKeptAcrossReads() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "FeedbackSenderTests-\(UUID())"))
        let first = InstallToken.current(defaults)
        XCTAssertNotNil(UUID(uuidString: first))
        XCTAssertEqual(first, first.lowercased())
        XCTAssertEqual(InstallToken.current(defaults), first)
        let other = try XCTUnwrap(UserDefaults(suiteName: "FeedbackSenderTests-\(UUID())"))
        XCTAssertNotEqual(InstallToken.current(other), first)
    }
}

/// The app and the Worker agree on the body: the app's encoding of a full report must equal the fixture
/// that `www/test/feedback.spec.ts` feeds to the Worker's parser. Change one side and this or that fails.
final class FeedbackContractTests: XCTestCase {
    func testTheAppEncodesTheWorkersFixture() throws {
        let www = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("www")
        // The public repository does not carry the site. Only the whole folder's absence skips this:
        // a fixture missing beside it still fails.
        try XCTSkipUnless(FileManager.default.fileExists(atPath: www.path), "the site's code is not in this copy")
        let fixture = www.appendingPathComponent("test/fixtures/app-feedback.json")
        let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 1, 2, 3])
        let report = FeedbackReport(reportId: "0b6c7d8e-1f2a-4b3c-8d4e-5f6a7b8c9d0e",
                                    token: "3f2a9c1e-6b7d-4e8f-9a0b-1c2d3e4f5a6b", what: "It jumped.\nTwice.",
                                    expected: "It stays.", contact: "tester@example.com", appVersion: "0.1.0",
                                    appBuild: "7", macOS: "Version 15.6 (Build 24G84)", accounts: 2,
                                    logs: "09:00:00.000 sync: done/ok", screenshot: .init(type: .png, data: png))
        let encoded = try XCTUnwrap(String(data: report.encoded(), encoding: .utf8))
        let expected = try String(contentsOf: fixture, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(encoded, expected)
    }
}
