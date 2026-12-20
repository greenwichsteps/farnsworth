import XCTest
@testable import MailStore

/// The store side of new-message notifications (GRE-385): unread INBOX mail newer than a moment.
final class UnreadInboxArrivalsTests: XCTestCase {
    private func store() async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertLabels(["INBOX", "UNREAD", "TRASH", "WORK"]
            .map { Label(id: $0, name: $0, type: $0 == "WORK" ? "user" : "system") })
        return s
    }

    private func add(_ s: MailStore, _ id: String, at seconds: TimeInterval, labels: [String]) async throws {
        try await s.upsertThreads([Thread(id: "t-\(id)")])
        try await s.upsertMessages([Message(id: id, threadId: "t-\(id)",
                                            internalDate: Date(timeIntervalSince1970: seconds))])
        try await s.upsertMessageLabels(labels.map { MessageLabel(messageId: id, labelId: $0) })
    }

    private let watermark = Date(timeIntervalSince1970: 1_000)

    func testItReturnsOnlyUnreadInboxMailNewerThanTheWatermark() async throws {
        let s = try await store()
        try await add(s, "new", at: 2_000, labels: ["INBOX", "UNREAD"])
        try await add(s, "old", at: 500, labels: ["INBOX", "UNREAD"])
        try await add(s, "read", at: 2_000, labels: ["INBOX"])
        try await add(s, "filtered", at: 2_000, labels: ["WORK", "UNREAD"])

        let arrivals = try await s.unreadInboxMessages(arrivedAfter: watermark, accounts: [Account.migratedID])

        XCTAssertEqual(arrivals.map(\.id), ["new"])
    }

    /// Trashed mail does not qualify for an Inbox query anywhere else (GRE-476), and a notification
    /// about something the user has already thrown away is the worst version of that.
    func testTrashedMailIsNotAnArrival() async throws {
        let s = try await store()
        try await add(s, "binned", at: 2_000, labels: ["INBOX", "UNREAD", "TRASH"])

        let arrivals = try await s.unreadInboxMessages(arrivedAfter: watermark, accounts: [Account.migratedID])

        XCTAssertTrue(arrivals.isEmpty, "a trashed message announced itself as new mail")
    }

    /// Newest first, because a collapsed burst opens the first of them.
    func testArrivalsComeBackNewestFirst() async throws {
        let s = try await store()
        try await add(s, "older", at: 2_000, labels: ["INBOX", "UNREAD"])
        try await add(s, "newer", at: 3_000, labels: ["INBOX", "UNREAD"])

        let arrivals = try await s.unreadInboxMessages(arrivedAfter: watermark, accounts: [Account.migratedID])

        XCTAssertEqual(arrivals.map(\.id), ["newer", "older"])
    }
}
