import XCTest
@testable import FarnsworthUI

/// What a failed draft write logs publicly: Gmail's status and one-word reason, never its message,
/// which can quote what was sent.
final class DraftWriteFailureLogTests: XCTestCase {
    private enum FakeGmailError: Error { case http(status: Int, body: String) }

    func testGmailsStatusAndReasonOnly() {
        let body = #"{"error": {"code": 400, "message": "Invalid To header: bob@secret.com", "errors": [{"reason": "invalidArgument"}]}}"#
        let summary = ComposeModel.writeFailureSummary(String(describing: FakeGmailError.http(status: 400, body: body)))
        XCTAssertEqual(summary, "HTTP 400 invalidArgument")
    }

    func testAnotherErrorIsNamedByItsCase() {
        // The domain and code since GRE-580 review I1 (was the bare type name): still no prose.
        XCTAssertEqual(ComposeModel.writeFailureSummary(String(describing: URLError(.timedOut))), "NSURLErrorDomain -1001")
        // A lower-case case rendering is kept only for the app's own case names (GRE-580 re-review).
        XCTAssertEqual(ComposeModel.writeFailureSummary("timeout(seconds: 30)"), "timeout")
        XCTAssertEqual(ComposeModel.writeFailureSummary("lookup(of: x)"), "error")
        XCTAssertEqual(ComposeModel.writeFailureSummary("FakeError.timeout(seconds: 30)"), "FakeError.timeout")
    }
}
