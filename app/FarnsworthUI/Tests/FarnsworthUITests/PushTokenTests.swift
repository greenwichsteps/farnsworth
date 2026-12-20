import XCTest
@testable import FarnsworthUI

/// The Apple push token, as the relay registration will read it (GRE-284).
@MainActor
final class PushTokenTests: XCTestCase {
    func testSetStoresTheTokenAsLowercaseHex() {
        let token = PushToken()
        XCTAssertNil(token.hex)
        token.set(Data([0x0a, 0xff]))
        XCTAssertEqual(token.hex, "0aff")
    }

    func testNextStartedBeforeSetReturnsTheHexAfterIt() async {
        let token = PushToken()
        let waiter = Task { await token.next() }
        await Task.yield()
        token.set(Data([0x0a, 0xff]))
        let got = await waiter.value
        XCTAssertEqual(got, "0aff")
    }

    func testTokenSetReportsAChange() {
        let token = PushToken()
        XCTAssertTrue(token.set(Data([0x01])), "the first token is a change")
        XCTAssertFalse(token.set(Data([0x01])), "the same token again is not")
        XCTAssertTrue(token.set(Data([0x02])), "a new token is")
    }

    func testNextReturnsAtOnceWhenAlreadyKnown() async {
        let token = PushToken()
        token.set(Data([0x01]))
        let got = await token.next()
        XCTAssertEqual(got, "01")
    }

    func testSeveralWaitersAllGetTheToken() async {
        let token = PushToken()
        let a = Task { await token.next() }
        let b = Task { await token.next() }
        await Task.yield()
        token.set(Data([0xab]))
        let ra = await a.value
        let rb = await b.value
        XCTAssertEqual(ra, "ab")
        XCTAssertEqual(rb, "ab")
    }
}
