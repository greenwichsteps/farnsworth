import XCTest
@testable import MailStore

/// The sidebar's unread badges (GRE-452).
///
/// The invariant these hold is not "count unread things" but "agree with the list you are labelling".
/// A badge that counts what the rows do not show is worse than no badge: it sends the user looking for
/// mail that is not there.
final class UnreadBadgeCountTests: XCTestCase {
    private func store() async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertLabels(["INBOX", "UNREAD", "TRASH", "WORK"]
            .map { Label(id: $0, name: $0, type: $0 == "WORK" ? "user" : "system") })
        try await s.upsertThreads([Thread(id: "t1")])
        return s
    }

    private func add(_ s: MailStore, _ id: String, thread: String = "t1",
                     at seconds: TimeInterval = 1, labels: [String]) async throws {
        try await s.upsertThreads([Thread(id: thread)])
        try await s.upsertMessages([Message(id: id, threadId: thread,
                                            internalDate: Date(timeIntervalSince1970: seconds))])
        try await s.upsertMessageLabels(labels.map { MessageLabel(messageId: id, labelId: $0) })
    }

    // MARK: threaded badges

    /// The defect. `summariesViaSQL` has ignored trashed messages since GRE-484, so this thread's row
    /// draws as READ; the badge was still counting it.
    func testAThreadWhoseOnlyUnreadMessageIsTrashedIsNotBadged() async throws {
        let s = try await store()
        try await add(s, "live", labels: ["INBOX"])
        try await add(s, "binned", at: 2, labels: ["INBOX", "UNREAD", "TRASH"])

        let counts = try await s.unreadThreadCounts(accounts: [Account.migratedID])

        XCTAssertNil(counts["INBOX"], "the badge counted a thread whose row shows no unread mail")
    }

    /// The other side of the same exclusion, and the one the first draft of these tests missed: the
    /// message carrying the LABEL is the trashed one. `trashExclusion` keeps that thread out of the
    /// label's list entirely, so badging it sends the user to a mailbox the thread is not in.
    func testAThreadWhoseOnlyLabelledMessageIsTrashedIsNotBadged() async throws {
        let s = try await store()
        try await add(s, "binned", labels: ["INBOX", "TRASH"])
        try await add(s, "unread", at: 2, labels: ["UNREAD"])

        let counts = try await s.unreadThreadCounts(accounts: [Account.migratedID])

        XCTAssertNil(counts["INBOX"], "the badge counted a thread that is not in the Inbox list")
    }

    /// The half GRE-452 proposed changing, and the reason it must NOT change: the list credits a
    /// thread to a label on ANY visible message and draws it unread on ANY visible message, without
    /// requiring the same one. Requiring it here would make the badge disagree with the rows.
    func testALabelAndUnreadOnDifferentVisibleMessagesStillCounts() async throws {
        let s = try await store()
        try await add(s, "labelled", labels: ["INBOX"])
        try await add(s, "unread", at: 2, labels: ["UNREAD"])

        let counts = try await s.unreadThreadCounts(accounts: [Account.migratedID])

        XCTAssertEqual(counts["INBOX"], 1, "the badge stopped matching the list it labels")
    }

    /// Trash lists a thread BECAUSE a message is trashed, so the exclusion inverts there, exactly as
    /// it does in `trashExclusion` and `visibleMessages`.
    func testTheTrashBadgeStillCountsTrashedUnreadMail() async throws {
        let s = try await store()
        try await add(s, "binned", labels: ["TRASH", "UNREAD"])

        let counts = try await s.unreadThreadCounts(accounts: [Account.migratedID])

        XCTAssertEqual(counts["TRASH"], 1, "the Trash badge excluded the only mail Trash contains")
    }

    func testAnOrdinaryUnreadThreadIsStillCounted() async throws {
        let s = try await store()
        try await add(s, "m1", labels: ["INBOX", "UNREAD"])

        let counts = try await s.unreadThreadCounts(accounts: [Account.migratedID])

        XCTAssertEqual(counts["INBOX"], 1)
    }

    // MARK: unthreaded badges

    /// Same rule, same reason: `messageSummaries(inLabel:)` does not list a trashed message outside
    /// the Trash, so counting one badges a row the list will not show.
    func testATrashedUnreadMessageIsNotBadgedInMessageMode() async throws {
        let s = try await store()
        try await add(s, "binned", labels: ["INBOX", "UNREAD", "TRASH"])

        let counts = try await s.unreadMessageCounts(accounts: [Account.migratedID])

        XCTAssertNil(counts["INBOX"])
    }

    func testTheTrashBadgeStillCountsInMessageMode() async throws {
        let s = try await store()
        try await add(s, "binned", labels: ["TRASH", "UNREAD"])

        let counts = try await s.unreadMessageCounts(accounts: [Account.migratedID])

        XCTAssertEqual(counts["TRASH"], 1)
    }

    /// Message mode DOES require both on one message, because each row is a message.
    func testMessageModeStillRequiresTheLabelAndUnreadOnOneMessage() async throws {
        let s = try await store()
        try await add(s, "labelled", labels: ["INBOX"])
        try await add(s, "unread", at: 2, labels: ["UNREAD"])

        let counts = try await s.unreadMessageCounts(accounts: [Account.migratedID])

        XCTAssertNil(counts["INBOX"], "a message row is unread only if that message is unread")
    }
}
