import XCTest
@testable import FarnsworthUI

final class EntitlementClientTests: XCTestCase {
    private final class Box: @unchecked Sendable {
        var request: URLRequest?
    }

    private func client(status: Int = 200, body: String, box: Box = Box()) -> EntitlementClient {
        EntitlementClient { request in
            box.request = request
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
            return (Data(body.utf8), response)
        }
    }

    private func json(_ box: Box) throws -> [String: String] {
        let body = try XCTUnwrap(box.request?.httpBody)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: String])
    }

    private let full = #"{"state":"subscribed","entitlement":"v1.a.b","trialUsed":true,"macs":[{"id":"abc","model":"Mac15,6","lastSeen":1700000000000}]}"#

    private func assertPost(_ box: Box, _ path: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(box.request?.url?.absoluteString, "https://push.farnsworthsteps.com/entitlement/" + path, file: file, line: line)
        XCTAssertEqual(box.request?.httpMethod, "POST", file: file, line: line)
        XCTAssertEqual(box.request?.value(forHTTPHeaderField: "Content-Type"), "application/json", file: file, line: line)
        XCTAssertEqual(box.request?.timeoutInterval, 15, file: file, line: line)
    }

    func testHandleMatchesKnownVector() {
        XCTAssertEqual(MacEntry.handle(forDeviceId: "dev-1"), "0388fb626ca89a127847443989334b8c")
    }

    func testRefreshSendsBodyAndParsesReply() async throws {
        let box = Box()
        let reply = try await client(body: full, box: box).refresh(deviceId: "d", model: "Mac15,6")
        assertPost(box, "refresh")
        XCTAssertEqual(try json(box), ["deviceId": "d", "model": "Mac15,6"])
        XCTAssertEqual(reply.state, "subscribed")
        XCTAssertEqual(reply.token, "v1.a.b")
        XCTAssertTrue(reply.trialUsed)
        XCTAssertEqual(reply.macs, [MacEntry(id: "abc", model: "Mac15,6", lastSeen: Date(timeIntervalSince1970: 1_700_000_000))])
    }

    func testReplyWithoutOptionalFields() async throws {
        let reply = try await client(body: #"{"state":"none","trialUsed":false}"#).refresh(deviceId: "d", model: "m")
        XCTAssertEqual(reply, EntitlementReply(state: "none", token: nil, trialUsed: false, macs: []))
    }

    /// The relay says whether it offers the subscription (`offer`); a reply without it counts as not offered.
    func testReplyCarriesWhetherTheRelayOffersTheSubscription() async throws {
        let on = try await client(body: #"{"state":"none","trialUsed":false,"offer":true}"#).refresh(deviceId: "d", model: "m")
        XCTAssertTrue(on.offer)
        let off = try await client(body: #"{"state":"none","trialUsed":false,"offer":false}"#).refresh(deviceId: "d", model: "m")
        XCTAssertFalse(off.offer)
        let absent = try await client(body: #"{"state":"none","trialUsed":false}"#).refresh(deviceId: "d", model: "m")
        XCTAssertFalse(absent.offer)
    }

    /// Task 13: the relay says whether it enforces; a reply without the field (an older relay) is not enforcing.
    func testReplyCarriesWhetherTheRelayRequiresAnEntitlement() async throws {
        let on = try await client(body: #"{"state":"none","trialUsed":false,"required":true}"#).refresh(deviceId: "d", model: "m")
        XCTAssertTrue(on.required)
        let off = try await client(body: #"{"state":"none","trialUsed":false,"required":false}"#).refresh(deviceId: "d", model: "m")
        XCTAssertFalse(off.required)
        let absent = try await client(body: #"{"state":"none","trialUsed":false}"#).refresh(deviceId: "d", model: "m")
        XCTAssertFalse(absent.required)
    }

    /// A paid subscription's reply says when it is paid through (milliseconds); trial, comp, none and an older
    /// relay send none.
    func testReplyCarriesThePaidThroughDateWhenTheRelaySendsIt() async throws {
        let paid = try await client(body: #"{"state":"subscribed","trialUsed":true,"paidThrough":1800000000000}"#)
            .refresh(deviceId: "d", model: "m")
        XCTAssertEqual(paid.paidThrough, Date(timeIntervalSince1970: 1_800_000_000))
        let absent = try await client(body: full).refresh(deviceId: "d", model: "m")
        XCTAssertNil(absent.paidThrough)
        let claimed = try await client(body: #"{"state":"subscribed","trialUsed":true,"paidThrough":1800086400000}"#)
            .claim(deviceId: "d", model: "m", token: "t", code: nil, remove: nil)
        XCTAssertEqual(claimed.paidThrough, Date(timeIntervalSince1970: 1_800_086_400))
    }

    func testStartTrial() async throws {
        let box = Box()
        _ = try await client(body: full, box: box).startTrial(deviceId: "d", model: "m")
        assertPost(box, "trial")
        XCTAssertEqual(try json(box), ["deviceId": "d", "model": "m"])
    }

    func testRequestLinkReturnsNothingAndSendsEmail() async throws {
        let box = Box()
        try await client(body: #"{"ok":true}"#, box: box).requestLink(deviceId: "d", email: "a@b.example")
        assertPost(box, "link")
        XCTAssertEqual(try json(box), ["deviceId": "d", "email": "a@b.example"])
    }

    func testClaimWithTokenOmitsAbsentKeys() async throws {
        let box = Box()
        _ = try await client(body: full, box: box).claim(deviceId: "d", model: "m", token: "tok", code: nil, remove: nil)
        assertPost(box, "claim")
        XCTAssertEqual(try json(box), ["deviceId": "d", "model": "m", "token": "tok"])
    }

    func testClaimWithCodeAndRemove() async throws {
        let box = Box()
        _ = try await client(body: full, box: box).claim(deviceId: "d", model: "m", token: nil, code: "12345678", remove: "h")
        XCTAssertEqual(try json(box), ["deviceId": "d", "model": "m", "code": "12345678", "remove": "h"])
    }

    func testRemoveMac() async throws {
        let box = Box()
        _ = try await client(body: full, box: box).removeMac(deviceId: "d", remove: "h")
        assertPost(box, "macs/remove")
        XCTAssertEqual(try json(box), ["deviceId": "d", "remove": "h"])
    }

    func testCheckoutAndPortalURLs() async throws {
        let box = Box()
        let url = try await client(body: #"{"url":"https://checkout.example/x"}"#, box: box).checkoutURL(deviceId: "d")
        assertPost(box, "checkout")
        XCTAssertEqual(try json(box), ["deviceId": "d"])
        XCTAssertEqual(url.absoluteString, "https://checkout.example/x")
        let box2 = Box()
        let portal = try await client(body: #"{"url":"https://billing.example/p"}"#, box: box2).portalURL(deviceId: "d")
        assertPost(box2, "portal")
        XCTAssertEqual(portal.absoluteString, "https://billing.example/p")
    }

    func testClaimCheckout() async throws {
        let box = Box()
        _ = try await client(body: full, box: box).claimCheckout(deviceId: "d", model: "m", session: "cs_1")
        assertPost(box, "checkout/claim")
        XCTAssertEqual(try json(box), ["deviceId": "d", "model": "m", "session": "cs_1"])
    }

    func testClaimCheckoutWithRemove() async throws {
        let box = Box()
        _ = try await client(body: full, box: box).claimCheckout(deviceId: "d", model: "m", session: "cs_1", remove: "h1")
        XCTAssertEqual(try json(box), ["deviceId": "d", "model": "m", "session": "cs_1", "remove": "h1"])
    }

    func testTooManyMacs() async {
        let body = #"{"error":"too_many_macs","macs":[{"id":"h1","model":"Mac1","lastSeen":1000}]}"#
        do {
            _ = try await client(status: 409, body: body).claim(deviceId: "d", model: "m", token: "t", code: nil, remove: nil)
            XCTFail("expected error")
        } catch {
            XCTAssertEqual(error as? EntitlementClientError,
                           .tooManyMacs([MacEntry(id: "h1", model: "Mac1", lastSeen: Date(timeIntervalSince1970: 1))]))
        }
    }

    /// Item 13: the relay asks which subscription this Mac should use. Handles only, never a raw id.
    func testChooseSubscription() async {
        let body = #"{"error":"choose_subscription","subscriptions":[{"id":"s1","through":4102444800000,"comp":true,"macs":["MacBook Air","Mac mini"],"current":true},{"id":"s2","through":1800000000000,"comp":false,"macs":[],"current":false},{"model":"no id"}]}"#
        do {
            _ = try await client(status: 409, body: body).claim(deviceId: "d", model: "m", token: "t", code: nil, remove: nil)
            XCTFail("expected error")
        } catch {
            XCTAssertEqual(error as? EntitlementClientError, .chooseSubscription([
                SubscriptionOption(id: "s1", through: Date(timeIntervalSince1970: 4_102_444_800), comp: true,
                                   macs: ["MacBook Air", "Mac mini"], current: true),
                SubscriptionOption(id: "s2", through: Date(timeIntervalSince1970: 1_800_000_000), comp: false,
                                   macs: [], current: false),
            ]))
        }
    }

    func testClaimWithChooseAndRemove() async throws {
        let box = Box()
        _ = try await client(body: full, box: box).claim(deviceId: "d", model: "m", token: nil, code: "12345678",
                                                         remove: "h1", choose: "s2")
        XCTAssertEqual(try json(box), ["deviceId": "d", "model": "m", "code": "12345678", "remove": "h1", "choose": "s2"])
    }

    func testOtherNon200IsRefusedWithKind() async {
        let cases: [(Int, String, String?)] = [
            (400, #"{"error":"invalid"}"#, "invalid"), (409, #"{"error":"already_subscribed"}"#, "already_subscribed"),
            (503, "nope", nil), (409, #"{"error":"not_complete"}"#, "not_complete"),
        ]
        for (status, body, kind) in cases {
            do {
                _ = try await client(status: status, body: body).refresh(deviceId: "d", model: "m")
                XCTFail("expected error")
            } catch {
                XCTAssertEqual(error as? EntitlementClientError, .refused(status: status, kind: kind))
            }
        }
    }

    func testMalformedReplies() async {
        for body in ["{}", "nope", #"{"trialUsed":false}"#] {
            do {
                _ = try await client(body: body).refresh(deviceId: "d", model: "m")
                XCTFail("expected error")
            } catch {
                XCTAssertEqual(error as? EntitlementClientError, .malformedReply)
            }
        }
        do {
            _ = try await client(body: "{}").checkoutURL(deviceId: "d")
            XCTFail("expected error")
        } catch {
            XCTAssertEqual(error as? EntitlementClientError, .malformedReply)
        }
        do {
            _ = try await client(body: "{}").portalURL(deviceId: "d")
            XCTFail("expected error")
        } catch {
            XCTAssertEqual(error as? EntitlementClientError, .malformedReply)
        }
    }
}
