import XCTest
@testable import GmailAPI

// GRE-300 session follow-up: GmailError had no LocalizedError, so `.localizedDescription` fell back to
// the generic "The operation couldn't be completed." — which is what a failed compose surfaced. It must
// carry a meaningful message (Gmail's own error text when present, else a status-based one).
final class GmailErrorTests: XCTestCase {
    private func isGenericDefault(_ s: String) -> Bool {
        let l = s.lowercased(); return l.contains("operation") && l.contains("completed")   // apostrophe-agnostic
    }

    func testHttpErrorSurfacesGmailBodyMessage() {
        let body = #"{"error":{"code":400,"message":"Invalid To header"}}"#
        let d = GmailError.http(status: 400, body: body).localizedDescription
        XCTAssertTrue(d.contains("Invalid To header"), "should surface Gmail's message; got: \(d)")
        XCTAssertFalse(isGenericDefault(d))
    }
    func testHttpErrorFallsBackToStatusWhenNoBodyMessage() {
        let d = GmailError.http(status: 503, body: "").localizedDescription
        XCTAssertTrue(d.contains("503") || d.lowercased().contains("unavailable"), "status fallback; got: \(d)")
        XCTAssertFalse(isGenericDefault(d))
    }
    func testHistoryTooOldHasDescription() {
        let d = GmailError.historyTooOld.localizedDescription
        XCTAssertFalse(d.isEmpty)
        XCTAssertFalse(isGenericDefault(d))
    }
}
