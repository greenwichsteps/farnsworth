import XCTest
import Foundation
@testable import GmailAPI

/// GRE-556: "this Mac cannot reach Google" is its own fact, decided from the error as `SignInExpired`
/// is, so Settings > Accounts can say Offline instead of quoting Foundation's prose as a sync failure.
final class NoConnectionTests: XCTestCase {
    func testNoInternetIsNoConnection() {
        XCTAssertTrue(NoConnection.matches(URLError(.notConnectedToInternet)))
        XCTAssertTrue(NoConnection.matches(URLError(.networkConnectionLost)))
        XCTAssertTrue(NoConnection.matches(URLError(.cannotFindHost)))
    }

    /// What `URLSession` actually throws across an `NSError` bridge.
    func testTheBridgedNSErrorIsNoConnection() {
        let error = NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet)
        XCTAssertTrue(NoConnection.matches(error))
    }

    /// Gmail answering with an error, a dead sign-in, or another URL failure is not "offline".
    func testOtherFailuresAreNotNoConnection() {
        XCTAssertFalse(NoConnection.matches(URLError(.badServerResponse)))
        XCTAssertFalse(NoConnection.matches(URLError(.cancelled)))
        XCTAssertFalse(NoConnection.matches(GmailError.http(status: 503, body: "")))
        XCTAssertFalse(NoConnection.matches(SignInExpired()))
    }
}
