import XCTest
@testable import FarnsworthUI
import MailStore

/// Every triage action with a MESSAGE target (GRE-448 §7.3). Each test asserts both halves: the store
/// state of the message AND its sibling, and exactly which `pending_mutation` rows were queued. Any of
/// them fails if the `.message` arm dispatched to the thread-level store call, which would change the
/// sibling too and queue a row for it. The `.thread` arms of untrash, applyLabel, moveToSpam and perform
/// are pinned here as well, under "Thread targets", because no other test calls those four with a
/// thread; the thread arms of the rest are covered by `TriageTests` (and `removeLabel`'s by
/// `ConversationCoordinatorTests`).
@MainActor
final class MessageTargetTriageTests: XCTestCase {
    actor FakeFlush: MutationFlushing {
        func flush() async -> FlushOutcome { FlushOutcome() }
    }

    /// One queued mutation, flattened so a single assertion pins exactly what would reach Gmail.
    struct Queued: Equatable {
        let messageID: String
        let add: [String]
        let remove: [String]
        let operation: String
    }

    /// One Inbox thread, t1: an older m1 and a newer m2.
    private func store() async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertLabels(["INBOX", "UNREAD", "STARRED", "SPAM", "TRASH", "CATEGORY_PERSONAL",
                                  "CATEGORY_SOCIAL", "CATEGORY_PROMOTIONS", "CATEGORY_UPDATES", "CATEGORY_FORUMS"]
            .map { Label(id: $0, name: $0, type: "system") } + [Label(id: "WORK", name: "Work", type: "user")])
        try await s.upsertThreads([Thread(id: "t1")])
        try await s.upsertMessages([
            Message(id: "m1", threadId: "t1", sender: "a@b.com", subject: "S",
                    internalDate: Date(timeIntervalSince1970: 1)),
            Message(id: "m2", threadId: "t1", sender: "c@d.com", subject: "S",
                    internalDate: Date(timeIntervalSince1970: 2)),
        ])
        try await s.upsertMessageLabels([MessageLabel(messageId: "m1", labelId: "INBOX"),
                                         MessageLabel(messageId: "m2", labelId: "INBOX")])
        return s
    }

    /// Replaces both messages' labels without queueing anything, to set up a starting state.
    private func relabel(_ s: MailStore, _ labels: [String]) async throws {
        try await s.replaceMessageLabels(
            forMessageIDs: ["m1", "m2"],
            with: ["m1", "m2"].flatMap { id in labels.map { MessageLabel(messageId: id, labelId: $0) } })
    }

    private func coordinator(_ s: MailStore) async -> MailboxCoordinator {
        let c = MailboxCoordinator(store: s, flush: FakeFlush())
        await c.start()
        return c
    }

    private func labels(_ s: MailStore, _ messageID: String) async throws -> Set<String> {
        try await s.labelIDs(forMessage: messageID)
    }

    private func queued(_ s: MailStore) async throws -> [Queued] {
        try await s.pendingMutations().map {
            Queued(messageID: $0.messageId, add: $0.addLabelIDs, remove: $0.removeLabelIDs, operation: $0.operation)
        }
    }

    func testArchiveTakesOnlyThatMessageOutOfTheInbox() async throws {
        let s = try await store()
        let c = await coordinator(s)

        await c.archive(.message("m2"))

        let m1 = try await labels(s, "m1")
        let m2 = try await labels(s, "m2")
        XCTAssertEqual(m2, [])
        XCTAssertEqual(m1, ["INBOX"], "the sibling stays in the Inbox")
        let q = try await queued(s)
        XCTAssertEqual(q, [Queued(messageID: "m2", add: [], remove: ["INBOX"], operation: "modify")])
    }

    func testMoveToLabelsAndArchivesOnlyThatMessage() async throws {
        let s = try await store()
        let c = await coordinator(s)

        await c.moveTo(.message("m2"), label: .primary("WORK"))

        let m1 = try await labels(s, "m1")
        let m2 = try await labels(s, "m2")
        XCTAssertEqual(m2, ["WORK"])
        XCTAssertEqual(m1, ["INBOX"])
        let q = try await queued(s)
        XCTAssertEqual(q, [Queued(messageID: "m2", add: ["WORK"], remove: ["INBOX"], operation: "modify")])
    }

    func testMoveToInboxRestoresOnlyThatMessage() async throws {
        let s = try await store()
        try await relabel(s, ["SPAM"])
        let c = await coordinator(s)

        await c.moveToInbox(.message("m2"))

        let m1 = try await labels(s, "m1")
        let m2 = try await labels(s, "m2")
        XCTAssertEqual(m2, ["INBOX"])
        XCTAssertEqual(m1, ["SPAM"])
        let q = try await queued(s)
        XCTAssertEqual(q, [Queued(messageID: "m2", add: ["INBOX"], remove: ["SPAM", "TRASH"], operation: "modify")])
    }

    func testMoveToSpamReportsOnlyThatMessage() async throws {
        let s = try await store()
        let c = await coordinator(s)

        await c.moveToSpam(.message("m2"))

        let m1 = try await labels(s, "m1")
        let m2 = try await labels(s, "m2")
        XCTAssertEqual(m2, ["SPAM"])
        XCTAssertEqual(m1, ["INBOX"])
        let q = try await queued(s)
        XCTAssertEqual(q, [Queued(messageID: "m2", add: ["SPAM"], remove: ["INBOX"], operation: "modify")])
    }

    func testNotSpamRescuesOnlyThatMessage() async throws {
        let s = try await store()
        try await relabel(s, ["SPAM"])
        let c = await coordinator(s)

        await c.notSpam(.message("m2"))

        let m1 = try await labels(s, "m1")
        let m2 = try await labels(s, "m2")
        XCTAssertEqual(m2, ["INBOX"])
        XCTAssertEqual(m1, ["SPAM"])
        let q = try await queued(s)
        XCTAssertEqual(q, [Queued(messageID: "m2", add: ["INBOX"], remove: ["SPAM"], operation: "modify")])
    }

    func testPerformDispatchesBothSpamDirectionsToThatMessage() async throws {
        let s = try await store()
        let c = await coordinator(s)

        await c.perform(.report, on: .message("m2"))
        let reported = try await labels(s, "m2")
        await c.perform(.notSpam, on: .message("m2"))

        XCTAssertEqual(reported, ["SPAM"])
        let m1 = try await labels(s, "m1")
        let m2 = try await labels(s, "m2")
        XCTAssertEqual(m2, ["INBOX"])
        XCTAssertEqual(m1, ["INBOX"])
        let q = try await queued(s)
        XCTAssertEqual(q.map(\.messageID), ["m2", "m2"])
    }

    func testApplyLabelAddsItToThatMessageOnly() async throws {
        let s = try await store()
        let c = await coordinator(s)

        await c.applyLabel(.message("m2"), label: .primary("WORK"))

        let m1 = try await labels(s, "m1")
        let m2 = try await labels(s, "m2")
        XCTAssertEqual(m2, ["INBOX", "WORK"])
        XCTAssertEqual(m1, ["INBOX"])
        let q = try await queued(s)
        XCTAssertEqual(q, [Queued(messageID: "m2", add: ["WORK"], remove: [], operation: "modify")])
    }

    func testRemoveLabelTakesItOffThatMessageOnly() async throws {
        let s = try await store()
        try await relabel(s, ["INBOX", "WORK"])
        let c = await coordinator(s)

        await c.removeLabel(.message("m2"), labelID: "WORK")

        let m1 = try await labels(s, "m1")
        let m2 = try await labels(s, "m2")
        XCTAssertEqual(m2, ["INBOX"])
        XCTAssertEqual(m1, ["INBOX", "WORK"])
        let q = try await queued(s)
        XCTAssertEqual(q, [Queued(messageID: "m2", add: [], remove: ["WORK"], operation: "modify")])
    }

    func testToggleStarStarsExactlyThatMessage() async throws {
        // m1 is the OLDER message on purpose: the thread arm stars the newest (`.newestMessage`), so a
        // wrong dispatch would star m2 instead.
        let s = try await store()
        let c = await coordinator(s)

        await c.toggleStar(.message("m1"))

        let m1 = try await labels(s, "m1")
        let m2 = try await labels(s, "m2")
        XCTAssertEqual(m1, ["INBOX", "STARRED"])
        XCTAssertEqual(m2, ["INBOX"])
        let q = try await queued(s)
        XCTAssertEqual(q, [Queued(messageID: "m1", add: ["STARRED"], remove: [], operation: "modify")])

        await c.toggleStar(.message("m1"))

        let off = try await labels(s, "m1")
        XCTAssertEqual(off, ["INBOX"], "the second press unstars it")
    }

    func testToggleReadFlipsThatMessageOnly() async throws {
        let s = try await store()
        let c = await coordinator(s)

        await c.toggleRead(.message("m2"))

        let m1 = try await labels(s, "m1")
        let m2 = try await labels(s, "m2")
        XCTAssertEqual(m2, ["INBOX", "UNREAD"])
        XCTAssertEqual(m1, ["INBOX"])
        let q = try await queued(s)
        XCTAssertEqual(q, [Queued(messageID: "m2", add: ["UNREAD"], remove: [], operation: "modify")])
    }

    func testTrashMovesOnlyThatMessage() async throws {
        let s = try await store()
        let c = await coordinator(s)

        await c.trash(.message("m2"))

        let m1 = try await labels(s, "m1")
        let m2 = try await labels(s, "m2")
        XCTAssertEqual(m2, ["TRASH"])
        XCTAssertEqual(m1, ["INBOX"])
        let q = try await queued(s)
        XCTAssertEqual(q, [Queued(messageID: "m2", add: ["TRASH"], remove: ["INBOX"], operation: "trash")])
    }

    func testUntrashRestoresOnlyThatMessage() async throws {
        let s = try await store()
        try await relabel(s, ["TRASH"])
        let c = await coordinator(s)

        await c.untrash(.message("m2"))

        let m1 = try await labels(s, "m1")
        let m2 = try await labels(s, "m2")
        XCTAssertEqual(m2, ["INBOX"])
        XCTAssertEqual(m1, ["TRASH"])
        let q = try await queued(s)
        XCTAssertEqual(q, [Queued(messageID: "m2", add: ["INBOX"], remove: ["TRASH"], operation: "untrash")])
    }

    func testRecategorizeMovesOnlyThatMessage() async throws {
        let s = try await store()
        try await relabel(s, ["INBOX", "CATEGORY_SOCIAL"])
        let c = await coordinator(s)

        await c.recategorize(.message("m2"), to: .promotions)

        let m1 = try await labels(s, "m1")
        let m2 = try await labels(s, "m2")
        XCTAssertEqual(m2, ["INBOX", "CATEGORY_PROMOTIONS"])
        XCTAssertEqual(m1, ["INBOX", "CATEGORY_SOCIAL"])
        let q = try await queued(s)
        XCTAssertEqual(q, [Queued(messageID: "m2", add: ["CATEGORY_PROMOTIONS"],
                                  remove: ["CATEGORY_PERSONAL", "CATEGORY_SOCIAL", "CATEGORY_UPDATES", "CATEGORY_FORUMS"],
                                  operation: "modify")])
    }

    // MARK: - In-pane actions on a single-message pane
    //
    // With threading off the pane holds one message, and the chip × and the message star act on the
    // pane's own target (GRE-447 invariant 1). These load the pane directly, with nothing selected, so
    // only `reading.target` can say what is on screen.

    func testTheInboxChipOnAMessagePaneArchivesOnlyThatMessage() async throws {
        // Fails if the chip × reaches past the message on screen to its thread: m1 would leave the Inbox
        // too and queue a row of its own.
        let s = try await store()
        let c = await coordinator(s)
        await c.reading.load(.message("m2"), accounts: [Account.migratedID])

        await c.removeLabelFromOpenConversation(labelID: "INBOX")

        let m1 = try await labels(s, "m1")
        let m2 = try await labels(s, "m2")
        XCTAssertEqual(m2, [])
        XCTAssertEqual(m1, ["INBOX"], "the sibling stays in the Inbox")
        let q = try await queued(s)
        XCTAssertEqual(q, [Queued(messageID: "m2", add: [], remove: ["INBOX"], operation: "modify")])
    }

    func testTheStarOnAMessagePaneStarsOnlyThatMessage() async throws {
        let s = try await store()
        let c = await coordinator(s)
        await c.reading.load(.message("m2"), accounts: [Account.migratedID])

        await c.toggleStarInOpenConversation(messageID: "m2", accountId: Account.migratedID)

        let m1 = try await labels(s, "m1")
        let m2 = try await labels(s, "m2")
        XCTAssertEqual(m2, ["INBOX", "STARRED"])
        XCTAssertEqual(m1, ["INBOX"])
        XCTAssertEqual(c.reading.messages.map(\.isStarred), [true], "the pane shows the star it just set")
        let q = try await queued(s)
        XCTAssertEqual(q, [Queued(messageID: "m2", add: ["STARRED"], remove: [], operation: "modify")])
    }

    // MARK: - Thread targets
    //
    // A thread target reaches every message of t1, so each test asserts BOTH messages and one queued row
    // per message. The rows are sorted before comparing: `pendingMutations()` orders by `createdAt`
    // alone, which is stored to the millisecond, and the store queues the two rows back to back, so
    // their order in the result is a tie SQLite may break either way.

    func testUntrashOnAThreadRestoresEveryMessage() async throws {
        let s = try await store()
        try await relabel(s, ["TRASH"])
        let c = await coordinator(s)

        await c.untrash(.thread("t1"))

        let m1 = try await labels(s, "m1")
        let m2 = try await labels(s, "m2")
        XCTAssertEqual(m1, ["INBOX"])
        XCTAssertEqual(m2, ["INBOX"])
        let q = try await queued(s).sorted { $0.messageID < $1.messageID }
        XCTAssertEqual(q, [Queued(messageID: "m1", add: ["INBOX"], remove: ["TRASH"], operation: "untrash"),
                           Queued(messageID: "m2", add: ["INBOX"], remove: ["TRASH"], operation: "untrash")])
    }

    func testApplyLabelOnAThreadAddsItToEveryMessage() async throws {
        let s = try await store()
        let c = await coordinator(s)

        await c.applyLabel(.thread("t1"), label: .primary("WORK"))

        let m1 = try await labels(s, "m1")
        let m2 = try await labels(s, "m2")
        XCTAssertEqual(m1, ["INBOX", "WORK"])
        XCTAssertEqual(m2, ["INBOX", "WORK"])
        let q = try await queued(s).sorted { $0.messageID < $1.messageID }
        XCTAssertEqual(q, [Queued(messageID: "m1", add: ["WORK"], remove: [], operation: "modify"),
                           Queued(messageID: "m2", add: ["WORK"], remove: [], operation: "modify")])
    }

    func testMoveToSpamOnAThreadReportsEveryMessage() async throws {
        let s = try await store()
        let c = await coordinator(s)

        await c.moveToSpam(.thread("t1"))

        let m1 = try await labels(s, "m1")
        let m2 = try await labels(s, "m2")
        XCTAssertEqual(m1, ["SPAM"])
        XCTAssertEqual(m2, ["SPAM"])
        let q = try await queued(s).sorted { $0.messageID < $1.messageID }
        XCTAssertEqual(q, [Queued(messageID: "m1", add: ["SPAM"], remove: ["INBOX"], operation: "modify"),
                           Queued(messageID: "m2", add: ["SPAM"], remove: ["INBOX"], operation: "modify")])
    }

    func testPerformDispatchesBothSpamDirectionsToEveryMessageOfAThread() async throws {
        let s = try await store()
        let c = await coordinator(s)

        await c.perform(.report, on: .thread("t1"))

        let reported1 = try await labels(s, "m1")
        let reported2 = try await labels(s, "m2")
        XCTAssertEqual(reported1, ["SPAM"])
        XCTAssertEqual(reported2, ["SPAM"])
        let reportRows = try await queued(s).sorted { $0.messageID < $1.messageID }
        XCTAssertEqual(reportRows,
                       [Queued(messageID: "m1", add: ["SPAM"], remove: ["INBOX"], operation: "modify"),
                        Queued(messageID: "m2", add: ["SPAM"], remove: ["INBOX"], operation: "modify")])

        await c.perform(.notSpam, on: .thread("t1"))

        let m1 = try await labels(s, "m1")
        let m2 = try await labels(s, "m2")
        XCTAssertEqual(m1, ["INBOX"])
        XCTAssertEqual(m2, ["INBOX"])
        // Nothing is flushed, so the report rows are still queued alongside the two rescue rows.
        let q = try await queued(s).sorted { ($0.messageID, $0.add.joined()) < ($1.messageID, $1.add.joined()) }
        XCTAssertEqual(q, [Queued(messageID: "m1", add: ["INBOX"], remove: ["SPAM"], operation: "modify"),
                           Queued(messageID: "m1", add: ["SPAM"], remove: ["INBOX"], operation: "modify"),
                           Queued(messageID: "m2", add: ["INBOX"], remove: ["SPAM"], operation: "modify"),
                           Queued(messageID: "m2", add: ["SPAM"], remove: ["INBOX"], operation: "modify")])
    }
}
