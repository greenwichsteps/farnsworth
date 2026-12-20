import XCTest
@testable import FarnsworthUI
import MailStore

final class LoginCodeNotificationTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func m(_ subject: String, snippet: String = "", age: TimeInterval = 30) -> MessageSummary {
        MessageSummary(accountId: Account.migratedID, id: UUID().uuidString, threadId: "t", subject: subject,
                       sender: "Example <no-reply@example.com>", snippet: snippet,
                       date: now.addingTimeInterval(-age), labelIds: ["INBOX", "UNREAD"], hasAttachments: false)
    }

    func testAnAlertCarriesItsCode() {
        let alerts = NewMailAlerts.build([m("552019 is your verification code"), m("Lunch?")], now: now)
        XCTAssertEqual(alerts.map(\.code), ["552019", nil])
    }

    func testASummaryAlertCarriesNoCode() {
        let many = (0..<6).map { _ in m("552019 is your verification code") }
        XCTAssertEqual(NewMailAlerts.build(many, now: now).map(\.code), [nil], "a summary of six names no single code")
    }

    func testAnOldMessageCarriesNoCode() {
        let alerts = NewMailAlerts.build([m("552019 is your verification code", age: 16 * 60)], now: now)
        XCTAssertEqual(alerts.map(\.code), [nil])
    }

    func testTheConstantsAreStable() {
        // The app target registers the category under this name; changing it orphans delivered notifications.
        XCTAssertEqual(NewMailNotification.codeCategory, "farnsworth.new-mail.code")
        XCTAssertEqual(NewMailNotification.copyCodeAction, "farnsworth.copy-code")
    }

    // MARK: I3

    func testAnAlertCarriesWhenItsCodedMessageArrived() {
        let alerts = NewMailAlerts.build([m("552019 is your verification code", age: 30), m("Lunch?")], now: now)
        XCTAssertEqual(alerts.map(\.receivedAt), [now.addingTimeInterval(-30), nil])
    }

    /// Copy Code copies only inside the window; after it, or with no arrival time, the caller opens.
    func testCopyCodeExpiresWithItsWindow() {
        let ref = MessageRef(accountId: Account.migratedID, id: "m1")
        var info: [AnyHashable: Any] = NewMailNotification.userInfo(for: ref)
        for (k, v) in NewMailNotification.codeInfo(code: "552019", receivedAt: now) { info[k] = v }
        XCTAssertEqual(NewMailNotification.copyableCode(userInfo: info, now: now.addingTimeInterval(LoginCode.window - 1)), "552019")
        XCTAssertNil(NewMailNotification.copyableCode(userInfo: info, now: now.addingTimeInterval(LoginCode.window)),
                     "at the window's end the code is gone (strict, like every other surface)")
        XCTAssertNil(NewMailNotification.copyableCode(userInfo: info, now: now.addingTimeInterval(3600)))
        XCTAssertNil(NewMailNotification.copyableCode(userInfo: [NewMailNotification.codeKey: "552019"], now: now),
                     "no arrival time: fail closed")
        XCTAssertNil(NewMailNotification.copyableCode(userInfo: NewMailNotification.userInfo(for: ref), now: now))
        XCTAssertEqual(NewMailNotification.target(from: info), ref, "the coded userInfo still opens its message")
    }
}
