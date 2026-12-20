import XCTest
import Foundation
import GmailAPI
@testable import GmailSync

/// The per-download timing line (founder, 2026-09-29) goes to the unified log, which is kept on disk. It
/// may say how long a download took and what KIND of failure ended it, never what the message was:
/// an HTTP error's body is Gmail's own text and can carry the message's id.
final class BodyFetchTimingTests: XCTestCase {
    func testAFailureIsNamedByKindWithoutGmailsResponseText() {
        let body = #"{"error":{"message":"Requested entity 1a0ef5d05dd942f8 was not found"}}"#
        XCTAssertEqual(BodyFetcher.errorKind(GmailError.http(status: 404, body: body)), "HTTP 404")
        XCTAssertEqual(BodyFetcher.errorKind(URLError(.timedOut)), "URLError \(URLError.Code.timedOut.rawValue)")
        XCTAssertEqual(BodyFetcher.errorKind(GmailError.pagingStalled), "pagingStalled")
    }
}
