import XCTest
@testable import MailStore

/// `toggleLabel(threadID:labelID:)` exists so the DIRECTION of a toggle is decided inside the same
/// write transaction that applies it. The app previously derived the direction from view state before
/// calling the store, which meant two rapid toggles could both read the pre-mutation value and fire the
/// same direction twice — losing the user's second press. That was papered over with a coordinator-level
/// in-flight guard (GRE-267) that dropped the second press outright; deciding in-transaction removes the
/// race instead of hiding it.
final class ToggleLabelTests: XCTestCase {
    /// A two-message thread. Thread-level label state is a UNION over its messages (see
    /// `MailStore.summarize`: `labelIds = Set(msgs.flatMap ...)`), so the toggle must match that.
    private func store() async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertLabels([Label(id: "INBOX", name: "Inbox", type: "system"),
                                  Label(id: "STARRED", name: "Starred", type: "system"),
                                  Label(id: "UNREAD", name: "Unread", type: "system")])
        try await s.upsertThreads([Thread(id: "T1")])
        try await s.upsertMessages([Message(id: "M1", threadId: "T1"),
                                    Message(id: "M2", threadId: "T1")])
        try await s.upsertMessageLabels([MessageLabel(messageId: "M1", labelId: "INBOX"),
                                         MessageLabel(messageId: "M2", labelId: "INBOX")])
        return s
    }

    private func starredMessageIDs(_ s: MailStore) async throws -> Set<String> {
        Set(try await s.messages(withLabel: "STARRED").map(\.id))
    }

    func testTogglesOnWhenAbsentFromEveryMessage() async throws {
        let s = try await store()

        let result = try await s.toggleLabel(threadID: "T1", labelID: "STARRED")

        XCTAssertTrue(result.turnedOn, "absent from the whole thread -> the toggle turns it on")
        let starred = try await starredMessageIDs(s)
        XCTAssertEqual(starred, ["M1", "M2"], "turning on applies to every message in the thread")
    }

    func testTogglesOffWhenPresentOnANYMessage() async throws {
        // The union semantic: the row shows a thread as starred when ANY message carries the label, so
        // pressing the shortcut must turn it OFF — not add it to the remaining messages.
        let s = try await store()
        try await s.upsertMessageLabels([MessageLabel(messageId: "M1", labelId: "STARRED")])

        let result = try await s.toggleLabel(threadID: "T1", labelID: "STARRED")

        XCTAssertFalse(result.turnedOn, "present on one message -> the thread reads starred -> the toggle turns it off")
        let starred = try await starredMessageIDs(s)
        XCTAssertTrue(starred.isEmpty, "turning off clears the label from every message")
    }

    func testEnqueuesOnePendingMutationPerMessageInTheRightDirection() async throws {
        let s = try await store()

        _ = try await s.toggleLabel(threadID: "T1", labelID: "STARRED")

        let q = try await s.pendingMutations()
        XCTAssertEqual(q.count, 2, "one mutation per message, matching applyLabelChange(threadID:)")
        XCTAssertTrue(q.allSatisfy { $0.addLabelIDs == ["STARRED"] && $0.removeLabelIDs.isEmpty })
        XCTAssertEqual(Set(q.map(\.messageId)), ["M1", "M2"])
    }

    func testSequentialTogglesAlternate() async throws {
        let s = try await store()

        let first = try await s.toggleLabel(threadID: "T1", labelID: "STARRED")
        let second = try await s.toggleLabel(threadID: "T1", labelID: "STARRED")
        let third = try await s.toggleLabel(threadID: "T1", labelID: "STARRED")

        XCTAssertEqual([first, second, third].map(\.turnedOn), [true, false, true])
        let starred = try await starredMessageIDs(s)
        XCTAssertEqual(starred, ["M1", "M2"], "odd number of toggles -> on")
    }

    /// The property the coordinator-level guard used to fake: N concurrent toggles must behave as N
    /// SEQUENTIAL toggles, because each decides its direction inside its own write transaction and
    /// SQLite admits one writer at a time. An even count therefore returns the thread to its original
    /// state, and the `true`/`false` results alternate with no duplicates.
    func testConcurrentTogglesSerializeAndAlternate() async throws {
        let s = try await store()
        let n = 8

        let results = await withTaskGroup(of: Bool.self) { group -> [Bool] in
            for _ in 0..<n {
                group.addTask { (try? await s.toggleLabel(threadID: "T1", labelID: "STARRED"))?.turnedOn ?? false }
            }
            var out: [Bool] = []
            for await r in group { out.append(r) }
            return out
        }

        XCTAssertEqual(results.filter { $0 }.count, n / 2,
                       "serialized toggles alternate, so exactly half turn the label on")
        let starred = try await starredMessageIDs(s)
        XCTAssertTrue(starred.isEmpty, "an even number of toggles returns the thread to unstarred")
        let q = try await s.pendingMutations()
        XCTAssertEqual(q.count, n * 2, "every toggle enqueues one mutation per message; none are lost")
    }
}

/// What the thread star should WRITE (GRE-427 review I2).
///
/// Verified against the live account 2026-09-10: starring the OLDER of a two-message thread returned
/// the whole thread from `is:starred`, while its sibling carried no `STARRED` label. Gmail's
/// thread-level star is a union, so one starred message IS a starred thread — not a degraded state.
/// Starring every message is therefore N times the work for the same result, and renders N filled
/// stars in the conversation view where a Gmail-starred thread shows one.
final class ThreadStarTargetsNewestTests: XCTestCase {
    private func store() async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertLabels([Label(id: "INBOX", name: "Inbox", type: "system"),
                                  Label(id: "STARRED", name: "Starred", type: "system")])
        try await s.upsertThreads([Thread(id: "T1")])
        try await s.upsertMessages([
            Message(id: "old", threadId: "T1", internalDate: Date(timeIntervalSince1970: 100)),
            Message(id: "mid", threadId: "T1", internalDate: Date(timeIntervalSince1970: 200)),
            Message(id: "new", threadId: "T1", internalDate: Date(timeIntervalSince1970: 300)),
        ])
        return s
    }

    func testStarringAThreadLabelsOnlyItsNewestMessage() async throws {
        let s = try await store()

        let result = try await s.toggleLabel(threadID: "T1", labelID: "STARRED", turnOnScope: .newestMessage)

        XCTAssertTrue(result.turnedOn)
        XCTAssertEqual(result.changed, ["new"], "and it reports the message it moved, for the undo")
        let starred = try await s.starredMessageIDs(inThread: "T1")
        XCTAssertEqual(starred, ["new"], "one label is enough; the thread star is a union")
    }

    func testStarringAThreadEnqueuesOneMutationNotOnePerMessage() async throws {
        let s = try await store()

        _ = try await s.toggleLabel(threadID: "T1", labelID: "STARRED", turnOnScope: .newestMessage)

        let q = try await s.pendingMutations()
        XCTAssertEqual(q.count, 1, "three messages should not mean three messages.modify calls")
        XCTAssertEqual(q.first?.messageId, "new")
    }

    func testUnstarringClearsEVERYMessage() async throws {
        // The inverse is deliberately asymmetric. Because the thread star is a union, leaving any one
        // message starred would leave the thread starred — so turn-OFF must sweep all of them, however
        // they came to be starred (Gmail, us, or a per-message click).
        let s = try await store()
        try await s.upsertMessageLabels([MessageLabel(messageId: "old", labelId: "STARRED"),
                                         MessageLabel(messageId: "mid", labelId: "STARRED")])

        let result = try await s.toggleLabel(threadID: "T1", labelID: "STARRED")

        XCTAssertFalse(result.turnedOn)
        let starred = try await s.starredMessageIDs(inThread: "T1")
        XCTAssertTrue(starred.isEmpty, "a survivor would keep the thread starred")
        // The sweep DELETES from all three; only two of them carried the label. An undo built from the
        // writes rather than the changes would star "new", which was never starred.
        XCTAssertEqual(Set(result.changed), ["old", "mid"], "a write is not a change")
    }

    func testTurnOffSweepsAllEvenWhenTheCALLERAsksForNewestOnly() async throws {
        // The production call passes `.newestMessage`, but every existing turn-OFF test passes the
        // DEFAULT — so none of them would fail if a future edit let the scope reach the OFF direction
        // too. This is the case that would: an OLDER message is starred (a per-message click, or
        // Gmail), and the press must still clear the thread completely.
        let s = try await store()
        try await s.upsertMessageLabels([MessageLabel(messageId: "old", labelId: "STARRED")])

        let result = try await s.toggleLabel(threadID: "T1", labelID: "STARRED", turnOnScope: .newestMessage)

        XCTAssertFalse(result.turnedOn)
        let starred = try await s.starredMessageIDs(inThread: "T1")
        XCTAssertTrue(starred.isEmpty, "scoping leaked into the OFF direction; the thread stays starred")
    }

    /// The fallback. A thread whose messages are ALL trashed has nothing visible outside the Trash,
    /// and the label still has to land somewhere: without it the write silently targets no message and
    /// the toggle reports ON while nothing is starred.
    func testAThreadWithNothingVisibleStillTakesTheLabel() async throws {
        let s = try await store()
        try await s.upsertLabels([Label(id: "TRASH", name: "TRASH", type: "system")])
        try await s.upsertMessageLabels([MessageLabel(messageId: "old", labelId: "TRASH"),
                                         MessageLabel(messageId: "mid", labelId: "TRASH"),
                                         MessageLabel(messageId: "new", labelId: "TRASH")])

        let result = try await s.toggleLabel(threadID: "T1", labelID: "STARRED", turnOnScope: .newestMessage)

        XCTAssertTrue(result.turnedOn)
        let starred = try await s.starredMessageIDs(inThread: "T1")
        XCTAssertEqual(starred, ["new"], "the toggle reported ON and starred nothing")
    }

    func testATaggedOlderMessageStillMakesTheThreadCountAsStarred() async throws {
        // The union property itself, which is what licenses starring only one: pressing the thread
        // star when only an OLD message carries the label must turn it OFF, not on.
        let s = try await store()
        try await s.upsertMessageLabels([MessageLabel(messageId: "old", labelId: "STARRED")])

        let result = try await s.toggleLabel(threadID: "T1", labelID: "STARRED")

        XCTAssertFalse(result.turnedOn, "the thread already reads as starred, so a press must clear it")
    }
}
