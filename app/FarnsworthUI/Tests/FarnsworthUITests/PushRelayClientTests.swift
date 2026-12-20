import XCTest
@testable import FarnsworthUI

final class PushRelayClientTests: XCTestCase {
    private final class Box: @unchecked Sendable {
        var request: URLRequest?
    }

    private static func response(_ request: URLRequest, _ status: Int) -> URLResponse {
        HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
    }

    private func client(status: Int = 200, body: String, box: Box = Box()) -> PushRelayClient {
        PushRelayClient { request in
            box.request = request
            return (Data(body.utf8), Self.response(request, status))
        }
    }

    func testRegisterSendsWireFormatAndParsesReply() async throws {
        let box = Box()
        let relay = client(body: #"{"pushKey":"k","labelIds":[]}"#, box: box)
        let reply = try await relay.register(idToken: "tok", address: "a@b.com", deviceId: "dev",
                                             apnsToken: "abcd", environment: .development, mode: .inbox)
        XCTAssertEqual(reply.pushKey, "k")
        XCTAssertEqual(reply.labelIds, [])
        let request = try XCTUnwrap(box.request)
        XCTAssertEqual(request.url?.absoluteString, "https://push.farnsworthsteps.com/register")
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer tok")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
        XCTAssertEqual(request.timeoutInterval, 15)
        let json = try JSONSerialization.jsonObject(with: try XCTUnwrap(request.httpBody)) as? [String: String]
        XCTAssertEqual(json, ["address": "a@b.com", "deviceId": "dev", "apnsToken": "abcd",
                              "environment": "development", "mode": "inbox"])
    }

    func testRegisterParsesLabelIds() async throws {
        let relay = client(body: #"{"pushKey":"k","labelIds":["INBOX"]}"#)
        let reply = try await relay.register(idToken: "t", address: "a", deviceId: "d",
                                             apnsToken: "ab", environment: .production, mode: .all)
        XCTAssertEqual(reply.labelIds, ["INBOX"])
    }

    func testNon200IsRefused() async {
        for status in [401, 403, 429, 503] {
            let relay = client(status: status, body: "{}")
            do {
                _ = try await relay.register(idToken: "t", address: "a", deviceId: "d",
                                             apnsToken: "ab", environment: .production, mode: .all)
                XCTFail("expected refusal")
            } catch {
                XCTAssertEqual(error as? PushRelayError, .refused(status: status))
            }
        }
    }

    func testMalformedReply() async {
        for body in ["{}", "nope", #"{"pushKey":"k"}"#] {
            let relay = client(body: body)
            do {
                _ = try await relay.register(idToken: "t", address: "a", deviceId: "d",
                                             apnsToken: "ab", environment: .production, mode: .all)
                XCTFail("expected malformed")
            } catch {
                XCTAssertEqual(error as? PushRelayError, .malformedReply)
            }
        }
    }

    func testUnregister() async throws {
        let box = Box()
        let relay = client(body: #"{"last":true}"#, box: box)
        let last = try await relay.unregister(idToken: "tok", address: "a@b.com", deviceId: "dev")
        XCTAssertTrue(last)
        let request = try XCTUnwrap(box.request)
        XCTAssertEqual(request.url?.path, "/unregister")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer tok")
        let json = try JSONSerialization.jsonObject(with: try XCTUnwrap(request.httpBody)) as? [String: String]
        XCTAssertEqual(json, ["address": "a@b.com", "deviceId": "dev"])
        let notLast = try await client(body: #"{"last":false}"#).unregister(idToken: "t", address: "a", deviceId: "d")
        XCTAssertFalse(notLast)
    }

    func testUnregisterMalformedAndRefused() async {
        do { _ = try await client(body: "{}").unregister(idToken: "t", address: "a", deviceId: "d"); XCTFail() }
        catch { XCTAssertEqual(error as? PushRelayError, .malformedReply) }
        do { _ = try await client(status: 401, body: "{}").unregister(idToken: "t", address: "a", deviceId: "d"); XCTFail() }
        catch { XCTAssertEqual(error as? PushRelayError, .refused(status: 401)) }
    }
}
