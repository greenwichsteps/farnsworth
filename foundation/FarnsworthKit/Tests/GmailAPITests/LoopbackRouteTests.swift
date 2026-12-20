import XCTest
@testable import GmailAPI

// GRE-270: the OAuth loopback listener kept waiting on ANY request without a `code` — including the
// `?error=access_denied` redirect Google sends when the user denies or aborts consent — so the
// sign-in spinner hung forever. The routing decision is pure and tested here; the NW plumbing that
// calls it (LoopbackListener.handle) stays live-only.
final class LoopbackRouteTests: XCTestCase {
    func testCodeWithMatchingStateSucceeds() {
        XCTAssertEqual(LoopbackRoute.classify(query: ["code": "abc", "state": "S"], expectedState: "S"),
                       .success(code: "abc"))
    }
    /// Security review, 2026-12-08: anything on this Mac (or a web page guessing the port) could end a
    /// sign-in by sending the loopback a request with a wrong state or an error and no state. A request
    /// that does not carry this sign-in's state is not Google's answer, so it is ignored.
    func testCodeWithMismatchedStateIsIgnored() {
        XCTAssertEqual(LoopbackRoute.classify(query: ["code": "abc", "state": "X"], expectedState: "S"),
                       .keepWaiting)
    }
    func testAnErrorWithoutThisSignInsStateIsIgnored() {
        XCTAssertEqual(LoopbackRoute.classify(query: ["error": "x"], expectedState: "S"), .keepWaiting)
        XCTAssertEqual(LoopbackRoute.classify(query: ["error": "x", "state": "X"], expectedState: "S"), .keepWaiting)
    }
    func testDeniedConsentErrorFailsInsteadOfHanging() {
        XCTAssertEqual(LoopbackRoute.classify(query: ["error": "access_denied", "state": "S"], expectedState: "S"),
                       .failure(.accessDenied))
    }
    func testStrayRequestWithoutCodeOrErrorKeepsWaiting() {
        // A favicon or partial request (neither code nor error) must NOT end the flow.
        XCTAssertEqual(LoopbackRoute.classify(query: [:], expectedState: "S"), .keepWaiting)
    }

    func testAccessDeniedHasFriendlyMessage() {
        // The sign-in failure card shows localizedDescription; a denied consent must read cleanly, not
        // "The operation couldn't be completed. (GmailAPI.OAuthError error N.)".
        let d = OAuthError.accessDenied.errorDescription ?? ""
        XCTAssertEqual(d, "Sign-in was canceled.")
        XCTAssertFalse(d.lowercased().contains("oautherror"))
    }
}
