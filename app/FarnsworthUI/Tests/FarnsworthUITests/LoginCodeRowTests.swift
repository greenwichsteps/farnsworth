import XCTest
@testable import FarnsworthUI
import MailStore

final class LoginCodeRowTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func message(subject: String, snippet: String, age: TimeInterval = 60,
                         labels: Set<String> = ["INBOX", "UNREAD"]) -> MessageSummary {
        MessageSummary(accountId: Account.migratedID, id: "m1", threadId: "t1", subject: subject,
                       sender: "Example <no-reply@example.com>", snippet: snippet,
                       date: now.addingTimeInterval(-age), labelIds: labels, hasAttachments: false)
    }

    func testAMessageRowCarriesItsCodeAndExpiry() {
        let rows = MailListModel.makeRows([message(subject: "552019 is your verification code", snippet: "")],
                                          suppress: [], userLabels: [:], now: now)
        XCTAssertEqual(rows.first?.loginCode, "552019")
        XCTAssertEqual(rows.first?.loginCodeExpires, now.addingTimeInterval(-60 + LoginCode.window))
    }

    func testRowWithoutTheCodeInItsSnippetOffersNothing() {
        let rows = MailListModel.makeRows([message(subject: "Code for signing in to Zoom",
                                                   snippet: "Hi Lee, We detected an unusual sign-in from a device")],
                                          suppress: [], userLabels: [:], now: now)
        XCTAssertNil(rows.first?.loginCode)
        XCTAssertNil(rows.first?.loginCodeExpires)
    }

    func testAnOldOrSpamRowOffersNothing() {
        let old = MailListModel.makeRows([message(subject: "552019 is your code", snippet: "", age: 20 * 60)],
                                         suppress: [], userLabels: [:], now: now)
        let spam = MailListModel.makeRows([message(subject: "552019 is your code", snippet: "", labels: ["SPAM"])],
                                          suppress: [], userLabels: [:], now: now)
        XCTAssertNil(old.first?.loginCode)
        XCTAssertNil(spam.first?.loginCode)
    }

    func testOnlyASingleMessageThreadOffersACode() {
        func thread(count: Int) -> ThreadSummary {
            ThreadSummary(accountId: Account.migratedID, id: "t1", subject: "552019 is your code",
                          latestDate: now.addingTimeInterval(-60), snippet: "",
                          participants: ["Example <no-reply@example.com>"], unreadCount: 1, draftCount: 0,
                          messageCount: count, labelIds: ["INBOX"], hasAttachments: false)
        }
        XCTAssertEqual(MailListModel.makeRows([thread(count: 1)], suppress: [], userLabels: [:], now: now).first?.loginCode, "552019")
        XCTAssertNil(MailListModel.makeRows([thread(count: 3)], suppress: [], userLabels: [:], now: now).first?.loginCode)
    }

    private func needsReload(generationChanged: Bool = false, expiry: Date?) -> Bool {
        MailboxCoordinator.listNeedsReload(generationChanged: generationChanged, dayChanged: false,
                                           formatsChanged: false, filterReleasesARow: false,
                                           carriedRowReleased: false, nextLoginCodeExpiry: expiry, now: now)
    }

    func testAnExpiredCodeMakesTheIdleTickReload() {
        XCTAssertTrue(needsReload(expiry: now.addingTimeInterval(-1)))
        XCTAssertTrue(needsReload(expiry: now), "at the expiry itself the code is gone (strict window)")
    }

    func testAnUnexpiredOrAbsentCodeDoesNotMakeTheIdleTickReload() {
        XCTAssertFalse(needsReload(expiry: now.addingTimeInterval(60)))
        XCTAssertFalse(needsReload(expiry: nil))
    }

    func testTheExistingReasonsStillReload() {
        XCTAssertTrue(needsReload(generationChanged: true, expiry: nil))
    }

    /// T1: a real load of two code rows, so the property under test is the model's own.
    @MainActor
    func testTheModelReportsTheSoonestExpiryOfItsRows() async throws {
        let s = try MailStore()
        try await s.upsertLabels([Label(id: "INBOX", name: "INBOX", type: "system")])
        try await s.upsertThreads([Thread(id: "t1"), Thread(id: "t2"), Thread(id: "t3")])
        try await s.upsertMessages([
            Message(id: "m1", threadId: "t1", sender: "Example <no-reply@example.com>",
                    subject: "552019 is your verification code", snippet: "", internalDate: now.addingTimeInterval(-60)),
            Message(id: "m2", threadId: "t2", sender: "Other <no-reply@other.com>",
                    subject: "771204 is your verification code", snippet: "", internalDate: now.addingTimeInterval(-300)),
            Message(id: "m3", threadId: "t3", sender: "Friend <friend@example.com>",
                    subject: "Lunch?", snippet: "", internalDate: now.addingTimeInterval(-30)),
        ])
        try await s.upsertMessageLabels(["m1", "m2", "m3"].map { MessageLabel(messageId: $0, labelId: "INBOX") })
        let model = MailListModel(store: s)
        await model.load(.systemLabel(id: "INBOX", name: "Inbox"), accounts: [Account.migratedID], now: now)
        XCTAssertEqual(model.rows.compactMap(\.loginCode).sorted(), ["552019", "771204"], "the fixture must load two code rows")
        XCTAssertEqual(model.nextLoginCodeExpiry, now.addingTimeInterval(-300 + LoginCode.window), "the older code expires first")
    }
}
