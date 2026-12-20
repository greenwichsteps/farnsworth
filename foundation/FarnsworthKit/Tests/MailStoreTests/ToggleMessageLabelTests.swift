import XCTest
@testable import MailStore

/// Message-level label toggle, for the per-message star in the conversation view.
///
/// Gmail's `STARRED` is a per-MESSAGE label, and Gmail's desktop client exposes both levels: a
/// thread star in the list, and an individual star on each message inside a conversation. The
/// thread-level `toggleLabel(threadID:labelID:)` already exists for the first; this is the second.
///
/// Same shape deliberately: the DIRECTION is decided inside the same write transaction that applies
/// it, so concurrent toggles serialize on SQLite's single writer rather than racing on a stale read.
final class ToggleMessageLabelTests: XCTestCase {
    private func store() async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertLabels([Label(id: "INBOX", name: "Inbox", type: "system"),
                                  Label(id: "STARRED", name: "Starred", type: "system")])
        try await s.upsertThreads([Thread(id: "T1")])
        try await s.upsertMessages([Message(id: "M1", threadId: "T1"),
                                    Message(id: "M2", threadId: "T1")])
        try await s.upsertMessageLabels([MessageLabel(messageId: "M1", labelId: "INBOX"),
                                         MessageLabel(messageId: "M2", labelId: "INBOX")])
        return s
    }

    private func starred(_ s: MailStore) async throws -> Set<String> {
        Set(try await s.messages(withLabel: "STARRED").map(\.id))
    }

    func testStarsOnlyTheOneMessage() async throws {
        // The whole point of the message-level control: its sibling in the same thread is untouched.
        let s = try await store()

        let on = try await s.toggleLabel(messageID: "M1", labelID: "STARRED")

        XCTAssertTrue(on)
        let after = try await starred(s)
        XCTAssertEqual(after, ["M1"], "M2 must not be dragged along")
    }

    func testTogglesBackOffLeavingSiblingsAlone() async throws {
        let s = try await store()
        _ = try await s.toggleLabel(messageID: "M1", labelID: "STARRED")
        _ = try await s.toggleLabel(messageID: "M2", labelID: "STARRED")

        let off = try await s.toggleLabel(messageID: "M1", labelID: "STARRED")

        XCTAssertFalse(off)
        let after = try await starred(s)
        XCTAssertEqual(after, ["M2"])
    }

    func testEnqueuesExactlyOneMutationForThatMessage() async throws {
        let s = try await store()

        _ = try await s.toggleLabel(messageID: "M1", labelID: "STARRED")

        let q = try await s.pendingMutations()
        XCTAssertEqual(q.count, 1, "message-level, so one mutation — not one per message in the thread")
        XCTAssertEqual(q.first?.messageId, "M1")
        XCTAssertEqual(q.first?.addLabelIDs, ["STARRED"])
    }

    func testConcurrentTogglesOnTheSameMessageSerialize() async throws {
        // Same property the thread-level toggle has: deciding direction inside the transaction means
        // N concurrent toggles behave as N sequential ones, so an even count is a no-op overall.
        let s = try await store()
        let n = 8

        let results = await withTaskGroup(of: Bool.self) { group -> [Bool] in
            for _ in 0..<n {
                group.addTask { (try? await s.toggleLabel(messageID: "M1", labelID: "STARRED")) ?? false }
            }
            var out: [Bool] = []
            for await r in group { out.append(r) }
            return out
        }

        XCTAssertEqual(results.filter { $0 }.count, n / 2)
        let after = try await starred(s)
        XCTAssertTrue(after.isEmpty, "an even number of toggles returns to unstarred")
    }
}

/// The read half the conversation view needs: which messages in this thread carry a star.
/// Mirrors `unreadMessageIDs(inThread:)`, which drives the same view's unread dots.
final class StarredMessageIDsTests: XCTestCase {
    private func store() async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertLabels([Label(id: "INBOX", name: "Inbox", type: "system"),
                                  Label(id: "STARRED", name: "Starred", type: "system")])
        try await s.upsertThreads([Thread(id: "T1"), Thread(id: "T2")])
        try await s.upsertMessages([Message(id: "M1", threadId: "T1"),
                                    Message(id: "M2", threadId: "T1"),
                                    Message(id: "M3", threadId: "T2")])
        return s
    }

    func testReturnsOnlyTheStarredMessagesOfThatThread() async throws {
        let s = try await store()
        try await s.upsertMessageLabels([MessageLabel(messageId: "M1", labelId: "STARRED"),
                                         MessageLabel(messageId: "M3", labelId: "STARRED")])

        let starred = try await s.starredMessageIDs(inThread: "T1")

        XCTAssertEqual(starred, ["M1"], "M2 is unstarred and M3 belongs to another thread")
    }

    func testIsEmptyWhenNothingInTheThreadIsStarred() async throws {
        let s = try await store()
        try await s.upsertMessageLabels([MessageLabel(messageId: "M1", labelId: "INBOX")])

        let starred = try await s.starredMessageIDs(inThread: "T1")

        XCTAssertTrue(starred.isEmpty)
    }
}
