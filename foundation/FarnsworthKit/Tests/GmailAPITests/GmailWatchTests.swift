import XCTest
@testable import GmailAPI

/// `users.watch` and `users.stop`: how the app asks Gmail to signal a Pub/Sub topic when a mailbox changes.
final class GmailWatchTests: XCTestCase {
    private final class Stub: URLProtocol {
        nonisolated(unsafe) static var captured: [(url: String, method: String, body: Data)] = []
        nonisolated(unsafe) static var reply = Data("{}".utf8)
        override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "gmail.googleapis.com" }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() {
            var body = request.httpBody ?? Data()
            if body.isEmpty, let stream = request.httpBodyStream {
                stream.open()
                var buf = [UInt8](repeating: 0, count: 4096)
                while stream.hasBytesAvailable {
                    let n = stream.read(&buf, maxLength: buf.count)
                    if n <= 0 { break }
                    body.append(buf, count: n)
                }
                stream.close()
            }
            Stub.captured.append((request.url!.absoluteString, request.httpMethod ?? "", body))
            let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Stub.reply)
            client?.urlProtocolDidFinishLoading(self)
        }
        override func stopLoading() {}
    }
    private struct Token: GmailTokenProvider { func accessToken() async throws -> String { "t" } }

    private let topic = "projects/farnsworth-steps/topics/gmail-push"

    override func setUp() {
        Stub.captured = []
        Stub.reply = Data(#"{"historyId":"9","expiration":"1767225600000"}"#.utf8)
        URLProtocol.registerClass(Stub.self)
    }
    override func tearDown() { URLProtocol.unregisterClass(Stub.self) }

    private func api() -> LiveGmailAPI { LiveGmailAPI(tokenProvider: Token(), account: "a", traffic: SyncTraffic()) }

    func testWatchPostsTheTopicAndTheLabelFilter() async throws {
        let w = try await api().watch(topicName: topic, labelIds: ["INBOX"])
        XCTAssertEqual(Stub.captured.count, 1)
        XCTAssertEqual(Stub.captured[0].url, "https://gmail.googleapis.com/gmail/v1/users/me/watch")
        XCTAssertEqual(Stub.captured[0].method, "POST")
        let body = try JSONSerialization.jsonObject(with: Stub.captured[0].body) as? [String: Any]
        XCTAssertEqual(Set(body?.keys.map { $0 } ?? []), ["topicName", "labelIds", "labelFilterBehavior"])
        XCTAssertEqual(body?["topicName"] as? String, topic)
        XCTAssertEqual(body?["labelIds"] as? [String], ["INBOX"])
        XCTAssertEqual(body?["labelFilterBehavior"] as? String, "INCLUDE")
        XCTAssertEqual(w.historyId, "9")
    }

    func testWatchWithNoLabelsSendsOnlyTheTopic() async throws {
        _ = try await api().watch(topicName: topic, labelIds: [])
        let body = try JSONSerialization.jsonObject(with: Stub.captured[0].body) as? [String: Any]
        XCTAssertEqual(Set(body?.keys.map { $0 } ?? []), ["topicName"])
        XCTAssertEqual(body?["topicName"] as? String, topic)
    }

    func testWatchDecodesTheReply() async throws {
        let w = try await api().watch(topicName: topic, labelIds: [])
        XCTAssertEqual(w.historyId, "9")
        XCTAssertEqual(w.expiration, "1767225600000")
    }

    func testStopWatchPostsToStop() async throws {
        Stub.reply = Data()
        try await api().stopWatch()
        XCTAssertEqual(Stub.captured.count, 1)
        XCTAssertEqual(Stub.captured[0].url, "https://gmail.googleapis.com/gmail/v1/users/me/stop")
        XCTAssertEqual(Stub.captured[0].method, "POST")
    }

    /// The notification extension wants only new messages: asking for added messages alone keeps
    /// label changes (each read, archive and star) out of its walk.
    func testHistoryCanAskForAddedMessagesOnly() async throws {
        Stub.reply = Data(#"{"historyId":"12"}"#.utf8)
        let (_, newest) = try await api().history(startHistoryId: "10", addedOnly: true)
        XCTAssertEqual(newest, "12")
        let url = try XCTUnwrap(Stub.captured.first?.url)
        XCTAssertTrue(url.contains("historyTypes=messageAdded"))
        XCTAssertFalse(url.contains("labelAdded"))
        XCTAssertFalse(url.contains("labelRemoved"))
        XCTAssertFalse(url.contains("messageDeleted"))
    }

    func testHistoryByDefaultAsksForEveryType() async throws {
        Stub.reply = Data(#"{"historyId":"12"}"#.utf8)
        _ = try await api().history(startHistoryId: "10")
        let url = try XCTUnwrap(Stub.captured.first?.url)
        for t in ["messageAdded", "messageDeleted", "labelAdded", "labelRemoved"] {
            XCTAssertTrue(url.contains("historyTypes=\(t)"), t)
        }
    }
}
