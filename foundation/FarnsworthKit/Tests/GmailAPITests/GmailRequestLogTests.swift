import XCTest
@testable import GmailAPI

/// GRE-584: the per-request log line, and the retry delay that honours Gmail's own "Retry after".
final class GmailRequestLogTests: XCTestCase {
    private func t(_ method: String, _ url: String) -> String {
        GmailRequestLog.template(method: method, url: URL(string: url)!)
    }

    /// Ids become {id}; query VALUES never appear (a search the user typed is a value).
    func testTheTemplateKeepsWordsAndDropsIdsAndValues() {
        XCTAssertEqual(t("GET", "https://gmail.googleapis.com/gmail/v1/users/me/messages/18f1a2b3c4d5e6f7?format=metadata&metadataHeaders=Subject"),
                       "GET /messages/{id}?format&metadataHeaders")
        XCTAssertEqual(t("GET", "https://gmail.googleapis.com/gmail/v1/users/me/messages?q=from%3Aada%40example.com%20secret&maxResults=500"),
                       "GET /messages?q&maxResults")
        XCTAssertEqual(t("GET", "https://gmail.googleapis.com/gmail/v1/users/me/history?startHistoryId=18730640&historyTypes=messageAdded&historyTypes=labelAdded"),
                       "GET /history?startHistoryId&historyTypes")
        XCTAssertEqual(t("POST", "https://gmail.googleapis.com/batch/gmail/v1"), "POST /batch/gmail/v1")
        XCTAssertEqual(t("DELETE", "https://gmail.googleapis.com/gmail/v1/users/me/settings/filters/ANe1BmhXyZ"),
                       "DELETE /settings/filters/{id}")
        let line = t("GET", "https://gmail.googleapis.com/gmail/v1/users/me/messages?q=quarterly%20report")
        XCTAssertFalse(line.contains("quarterly"), "a search term must never reach the log")
    }

    func testReasonAndRetryAfterAreReadFromGooglesRefusal() throws {
        let body = #"{"error":{"code":403,"message":"User-rate limit exceeded.  Retry after 2026-11-10T05:12:34.567Z","errors":[{"message":"User-rate limit exceeded.  Retry after 2026-11-10T05:12:34.567Z","domain":"usageLimits","reason":"rateLimitExceeded"}],"status":"PERMISSION_DENIED"}}"#
        XCTAssertEqual(GmailRequestLog.reason(in: body), "rateLimitExceeded")
        let after = try XCTUnwrap(GmailRequestLog.retryAfter(in: body))
        XCTAssertEqual(after.timeIntervalSince1970, 1_794_287_554.567, accuracy: 0.01)
        XCTAssertNil(GmailRequestLog.retryAfter(in: #"{"error":{"code":429,"message":"Too many requests"}}"#))
        XCTAssertNil(GmailRequestLog.reason(in: "not json"))
    }

    /// Gmail's own time wins over exponential backoff, at least a second and at most two minutes.
    func testTheRetryDelayHonoursGmailsRetryAfter() {
        let now = Date(timeIntervalSince1970: 1_794_287_500)
        let body = "Retry after 2026-11-10T05:12:34.567Z"   // 54.567 s after `now`
        let d = LiveGmailAPI.retryDelay(attempt: 0, body: body, now: now)
        XCTAssertEqual(d, 54.567, accuracy: 0.6)
        let far = LiveGmailAPI.retryDelay(attempt: 0, body: "Retry after 2026-11-10T09:00:00Z", now: now)
        XCTAssertLessThanOrEqual(far, 120.5)
        let past = LiveGmailAPI.retryDelay(attempt: 0, body: "Retry after 2026-11-10T00:00:00Z", now: now)
        XCTAssertGreaterThanOrEqual(past, 1)
        let plain = LiveGmailAPI.retryDelay(attempt: 3, body: "rateLimitExceeded", now: now)
        XCTAssertEqual(plain, 8, accuracy: 0.6, "no Retry after: exponential, as before")
    }
}
