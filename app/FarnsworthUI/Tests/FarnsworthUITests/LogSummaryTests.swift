import XCTest
@testable import FarnsworthUI
import MailStore

/// GRE-580 review I1: the `.public` half of the sync, backfill and draft-header failure lines carries
/// codes only, never the error's prose (which can quote an address or a URL).
final class LogSummaryTests: XCTestCase {
    private enum FakeGmailError: Error { case http(status: Int, body: String) }

    func testGmailsHTTPErrorKeepsStatusAndReasonOnly() {
        let body = #"{"error":{"code":400,"message":"Invalid To header: lee@example.com","errors":[{"reason":"invalidArgument"}]}}"#
        let summary = LogSummary.failure(String(describing: FakeGmailError.http(status: 400, body: body)))
        XCTAssertEqual(summary, "HTTP 400 invalidArgument")
    }

    /// `AccountSyncFailure.message` is the localized text, as LiveSync records it.
    func testTheLocalizedTextsTheSyncLogCarries() {
        let cases: [(String, String)] = [
            ("Gmail: Invalid To header: lee@example.com", "error"),
            ("Not authorized (HTTP 401); you may need to sign in again.", "HTTP 401"),
            ("Gmail is temporarily unavailable (HTTP 503); please try again shortly.", "HTTP 503"),
            ("The operation couldn't be completed. (GmailSync.SyncError error 2.)", "GmailSync.SyncError error 2"),
            ("https://evil.example/lee@example.com failed", "error"),
        ]
        for (text, expected) in cases {
            let summary = LogSummary.failure(text)
            XCTAssertEqual(summary, expected, text)
            XCTAssertFalse(summary.contains("@"), text)
            XCTAssertFalse(summary.contains("Invalid"), text)
        }
    }

    func testAnNSErrorKeepsDomainAndCode() {
        let described = String(describing: URLError(.notConnectedToInternet))
        XCTAssertEqual(LogSummary.failure(described), "NSURLErrorDomain -1009")
    }

    /// Security review: only a Swift case or type rendering may lead; an address or host never does.
    func testALeadingAddressOrHostIsNeverKept() {
        XCTAssertEqual(LogSummary.failure("user@host failed"), "error")
        XCTAssertEqual(LogSummary.failure("mail.example.com: refused"), "error")
        XCTAssertEqual(LogSummary.failure("GmailError.http(code: 7, body: \"x\")"), "GmailError.http")
        // With a status, the status rule answers first, which says more and is still only a code.
        XCTAssertEqual(LogSummary.failure("GmailError.http(status: 400, body: \"x\")"), "HTTP 400")
        XCTAssertEqual(LogSummary.failure("URLError(_nsError: something)"), "URLError")
        // The app's own case names are kept, bare or with a payload; any other lower-case word is not.
        XCTAssertEqual(LogSummary.failure("pagingStalled"), "pagingStalled")
        XCTAssertEqual(LogSummary.failure("historyTooOld"), "historyTooOld")
        XCTAssertEqual(LogSummary.failure("timedOut"), "timedOut")
        XCTAssertEqual(LogSummary.failure("someone"), "error")
        XCTAssertEqual(LogSummary.failure("someone(x)"), "error")
    }

    /// Second security review: no end-of-string branch, an upper-case first segment, then "(".
    func testOnlyATypeRenderingFollowedByAParenthesisIsKept() {
        XCTAssertEqual(LogSummary.failure("mail.example.com"), "error")
        XCTAssertEqual(LogSummary.failure("mail.example.com\n"), "error")
        XCTAssertEqual(LogSummary.failure("Mail.Example.com(x)"), "error", "a domain-shaped last segment")
        XCTAssertEqual(LogSummary.failure("Mail.Example(x)"), "Mail.Example", "type-shaped: judged a type rendering")
        XCTAssertEqual(LogSummary.failure("GmailError"), "GmailError")
        XCTAssertEqual(LogSummary.failure("CancellationError()"), "CancellationError")
        XCTAssertEqual(LogSummary.failure("CancellationError"), "CancellationError")
        XCTAssertEqual(LogSummary.failure("SomeHost"), "error", "a bare name not on the list")
    }

    func testNothingLongerThanAnIdentifier() {
        XCTAssertEqual(LogSummary.failure("A" + String(repeating: "a", count: 99) + "(x)").count, 40)
        XCTAssertEqual(LogSummary.failure("   spaces first"), "error")
    }

    /// GRE-580 re-review: from the error itself, an Optional unwraps, and still no free text.
    func testFromTheErrorItself() {
        typealias Fake = LogSummaryFakeError
        let body = #"{"error":{"message":"Invalid To header: lee@example.com"}}"#
        XCTAssertEqual(LogSummary.failure(Fake.http(status: 429, body: body)), "HTTP 429")
        XCTAssertEqual(LogSummary.failure(Fake.pagingStalled), "pagingStalled")
        let wrapped: (any Error)? = Fake.pagingStalled
        XCTAssertEqual(LogSummary.failure(String(describing: wrapped)), "pagingStalled")
        XCTAssertEqual(LogSummary.failure(String(describing: Optional<any Error>.none)), "no error")
        XCTAssertEqual(LogSummary.failure("Optional(user@host failed)"), "error")
        XCTAssertEqual(LogSummary.failure("Optional(GmailAPI.GmailError.pagingStalled)"), "pagingStalled")
        XCTAssertEqual(LogSummary.failure("Mail.Example.someone"), "error")
    }
}

/// Module level, so `String(describing:)` renders it as a real error type would ("Module.Type.case").
enum LogSummaryFakeError: Error { case http(status: Int, body: String), pagingStalled }
