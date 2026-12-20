import XCTest
@testable import FarnsworthUI
import MailStore

/// The unified-log record of a posted new-mail notification (category `notifications`), so a live
/// check can read the log instead of screen-capturing the notification area. Public fields only: what
/// was posted, how many messages it covers and whether it carries Copy Code. Never the sender, subject,
/// snippet, address or the code.
final class NotificationLogLineTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func m(_ subject: String, sender: String = "Ada Lovelace <ada@private.example>") -> MessageSummary {
        MessageSummary(accountId: "acct-secret", id: UUID().uuidString, threadId: "t", subject: subject,
                       sender: sender, snippet: "snippet words here",
                       date: now.addingTimeInterval(-30), labelIds: ["INBOX", "UNREAD"], hasAttachments: false)
    }

    func testOneMessageWithACode() throws {
        let alert = try XCTUnwrap(NewMailAlerts.build([m("552019 is your verification code")], now: now).first)
        XCTAssertEqual(alert.code, "552019", "sanity: the fixture must carry a code")
        XCTAssertEqual(NewMailNotification.logLine(for: alert),
                       "posted new-mail notification: 1 message, Copy Code: yes")
    }

    func testOneMessageWithoutACode() throws {
        let alert = try XCTUnwrap(NewMailAlerts.build([m("Lunch?")], now: now).first)
        XCTAssertEqual(NewMailNotification.logLine(for: alert),
                       "posted new-mail notification: 1 message, Copy Code: no")
    }

    /// A burst over the limit is one summary notification; it says how many it covers.
    func testASummaryCountsTheMessagesItCovers() throws {
        let many = (0..<7).map { _ in m("Lunch?") }
        let alerts = NewMailAlerts.build(many, now: now)
        XCTAssertEqual(alerts.count, 1, "sanity: seven messages make one summary")
        XCTAssertEqual(NewMailNotification.logLine(for: alerts[0]),
                       "posted new-mail notification: 7 messages, Copy Code: no")
    }

    /// The line is logged `.public`, so nothing private may reach it whatever the alert holds.
    func testTheLineHoldsNothingPrivate() throws {
        let alert = try XCTUnwrap(NewMailAlerts.build([m("552019 is your verification code")], now: now).first)
        let line = NewMailNotification.logLine(for: alert)
        for secret in ["552019", "Ada", "ada@private.example", "verification", "snippet", "acct-secret",
                       alert.messageID] {
            XCTAssertFalse(line.contains(secret), "the public log line leaks \(secret): \(line)")
        }
    }
}
