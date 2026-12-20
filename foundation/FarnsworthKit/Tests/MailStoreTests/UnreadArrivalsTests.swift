import XCTest
@testable import MailStore

/// Notifications set to All Mail (founder, 2026-09-29): unread arrivals anywhere but spam and trash,
/// never your own sent mail or drafts.
final class UnreadArrivalsTests: XCTestCase {
    private let a = Account.migratedID
    private let b = "second"

    private func store() async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertAccount(Account(id: b, email: "b@x.com", sortIndex: 1))
        for account in [a, b] {
            try await s.upsertLabels(["INBOX", "UNREAD", "SENT", "DRAFT", "SPAM", "TRASH", "Label_1"].map {
                Label(id: $0, name: $0, type: "system", accountId: account)
            })
            try await s.upsertThreads([Thread(id: "t", accountId: account)])
        }
        return s
    }

    private func add(_ s: MailStore, _ id: String, account: String? = nil, labels: [String], second: Double = 10) async throws {
        let account = account ?? a
        try await s.upsertMessages([Message(id: id, threadId: "t", subject: id,
                                            internalDate: Date(timeIntervalSince1970: second), accountId: account)])
        try await s.upsertMessageLabels(labels.map { MessageLabel(messageId: id, labelId: $0, accountId: account) })
    }

    func testUnreadMailAnywhereButSpamTrashSentAndDrafts() async throws {
        let s = try await store()
        try await add(s, "inbox", labels: ["INBOX", "UNREAD"])
        try await add(s, "filtered", labels: ["Label_1", "UNREAD"])
        try await add(s, "read", labels: ["Label_1"])
        try await add(s, "spam", labels: ["SPAM", "UNREAD"])
        try await add(s, "trash", labels: ["TRASH", "UNREAD"])
        try await add(s, "sent", labels: ["SENT", "UNREAD"])
        try await add(s, "to-self", labels: ["SENT", "INBOX", "UNREAD"])
        try await add(s, "draft", labels: ["DRAFT", "UNREAD"])
        try await add(s, "old", labels: ["Label_1", "UNREAD"], second: 1)

        let got = try await s.unreadMessages(arrivedAfter: Date(timeIntervalSince1970: 5), accounts: [a])

        XCTAssertEqual(Set(got.map(\.id)), ["inbox", "filtered", "to-self"],
                       "mail to yourself notifies under Inbox, so All Mail must include it")
    }

    func testOnlyTheNamedAccounts() async throws {
        let s = try await store()
        try await add(s, "mine", account: a, labels: ["Label_1", "UNREAD"])
        try await add(s, "theirs", account: b, labels: ["Label_1", "UNREAD"])

        let got = try await s.unreadMessages(arrivedAfter: .distantPast, accounts: [b])

        XCTAssertEqual(got.map(\.id), ["theirs"])
        XCTAssertEqual(got.map(\.accountId), [b])
    }
}
