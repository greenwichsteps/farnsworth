import XCTest
@testable import FarnsworthUI
import MailStore

/// Per-message stars in the conversation view (the second of the two levels Gmail desktop exposes;
/// the first is the thread star on the list row, which `TriageTests` covers).
@MainActor
final class MessageStarTests: XCTestCase {
    actor FakeFlush: MutationFlushing {
        private(set) var flushes = 0
        func flush() async -> FlushOutcome { flushes += 1; return FlushOutcome() }
    }

    /// A flush that parks until the test lets it go, so the window between the OPTIMISTIC apply and the
    /// network completing is observable. Gated rather than timed: this codebase has merged two flaky
    /// wall-clock tests already, and a sleep here would be racing its own margin.
    actor GatedFlush: MutationFlushing {
        private var waiting: CheckedContinuation<Void, Never>?
        private var started = false
        func flush() async -> FlushOutcome {
            started = true
            await withCheckedContinuation { waiting = $0 }
            return FlushOutcome()
        }
        func hasStarted() -> Bool { started }
        func release() { waiting?.resume(); waiting = nil }
    }

    /// Poll until the flush is parked, bounded — an unbounded wait hangs the suite instead of failing.
    private func awaitFlushStart(_ flush: GatedFlush) async throws {
        for _ in 0..<2000 {
            if await flush.hasStarted() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("the flush never started")
    }

    /// A two-message thread, neither starred.
    private func store() async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertLabels([Label(id: "INBOX", name: "INBOX", type: "system"),
                                  Label(id: "STARRED", name: "STARRED", type: "system")])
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

    func testTheReadingPaneReportsWhichMessagesAreStarred() async throws {
        let s = try await store()
        try await s.upsertMessageLabels([MessageLabel(messageId: "m2", labelId: "STARRED")])
        let model = ReadingPaneModel(store: s)

        await model.load(.thread("t1"), accounts: [Account.migratedID])

        XCTAssertEqual(model.messages.map(\.isStarred), [false, true])
    }

    func testStarringOneMessageLeavesItsSiblingAlone() async throws {
        let s = try await store()
        let c = MailboxCoordinator(store: s, flush: FakeFlush())
        await c.start()
        await c.select(.thread("t1"))

        await c.toggleStarInOpenConversation(messageID: "m1", accountId: Account.migratedID)

        XCTAssertEqual(c.reading.messages.map(\.isStarred), [true, false])
        let starred = try await s.starredMessageIDs(inThread: "t1")
        XCTAssertEqual(starred, ["m1"], "only that message reaches the store")
    }

    func testStarringAMessageDoesNotDisturbTheOpenConversation() async throws {
        // The reason this is a surgical update and not a `reading.load()`: reloading re-seeds
        // `expanded` from the default policy and rebuilds every RenderBody, which would re-expand
        // whatever the reader had collapsed and reset the scroll of every WKWebView in the pane.
        let s = try await store()
        let c = MailboxCoordinator(store: s, flush: FakeFlush())
        await c.start()
        await c.select(.thread("t1"))
        c.reading.toggleExpanded("m2")             // the reader collapses the latest message
        let expanded = c.reading.expanded

        await c.toggleStarInOpenConversation(messageID: "m1", accountId: Account.migratedID)

        XCTAssertEqual(c.reading.expanded, expanded, "the pane was reloaded instead of updated in place")
    }

    func testUnstarringTogglesBackOff() async throws {
        let s = try await store()
        let c = MailboxCoordinator(store: s, flush: FakeFlush())
        await c.start()
        await c.select(.thread("t1"))
        await c.toggleStarInOpenConversation(messageID: "m1", accountId: Account.migratedID)

        await c.toggleStarInOpenConversation(messageID: "m1", accountId: Account.migratedID)

        XCTAssertEqual(c.reading.messages.map(\.isStarred), [false, false])
        let starred = try await s.starredMessageIDs(inThread: "t1")
        XCTAssertTrue(starred.isEmpty)
    }

    func testStarringAMessageStarsTheThreadInTheList() async throws {
        // Gmail's semantic: a thread reads as starred when ANY of its messages is. That falls out of
        // `ThreadSummary.labelIds` being the union over the thread, so the list row lights up too.
        let s = try await store()
        let c = MailboxCoordinator(store: s, flush: FakeFlush())
        await c.start()
        await c.reading.load(.thread("t1"), accounts: [Account.migratedID])   // the star is drawn inside the open conversation
        XCTAssertEqual(c.list.rows.first?.isStarred, false, "precondition")

        await c.toggleStarInOpenConversation(messageID: "m1", accountId: Account.migratedID)

        XCTAssertEqual(c.list.rows.first?.isStarred, true)
    }

    // MARK: - the thread star against an open conversation (review C1)

    func testStarringTheThreadFillsTheStarInTheOpenConversation() async throws {
        // `applyStoreChange` reloads the list and the sidebar but never the pane, so a thread-level
        // star left the open conversation showing HOLLOW stars indefinitely. Worse than cosmetic: the
        // next click on one of those hollow stars found STARRED already present in the store and
        // silently UNSTARRED the message — a click that looks dead and does damage.
        let s = try await store()
        let c = MailboxCoordinator(store: s, flush: FakeFlush())
        await c.start()
        await c.select(.thread("t1"))
        XCTAssertEqual(c.reading.messages.map(\.isStarred), [false, false], "precondition")

        await c.toggleStar(.thread("t1"))

        XCTAssertEqual(c.reading.messages.map(\.isStarred), [false, true],
                       "the open conversation must show the thread star, on the newest message")
    }

    func testUnstarringTheThreadClearsTheStarsInTheOpenConversation() async throws {
        let s = try await store()
        let c = MailboxCoordinator(store: s, flush: FakeFlush())
        await c.start()
        await c.select(.thread("t1"))
        await c.toggleStar(.thread("t1"))

        await c.toggleStar(.thread("t1"))

        XCTAssertEqual(c.reading.messages.map(\.isStarred), [false, false])
    }

    func testAThreadStarStillDoesNotDisturbTheOpenConversation() async throws {
        // The C1 fix must not reintroduce what GRE-427 was careful to avoid: refreshing the stars is
        // an in-place field update, never a `load()`, so collapsed messages stay collapsed.
        let s = try await store()
        let c = MailboxCoordinator(store: s, flush: FakeFlush())
        await c.start()
        await c.select(.thread("t1"))
        c.reading.toggleExpanded("m2")
        let expanded = c.reading.expanded

        await c.toggleStar(.thread("t1"))

        XCTAssertEqual(c.reading.expanded, expanded, "the pane was reloaded instead of refreshed")
    }

    func testTheStarAppearsBeforeTheNetworkFlushFinishes() async throws {
        // The optimistic half. A refresh that only runs AFTER `flushSerialized()` still ends up
        // correct, so the other tests pass either way — but the user would watch the star lag a
        // network round-trip, which is exactly the "⇧⌘L felt laggy" report of 2026-09-09.
        let s = try await store()
        let flush = GatedFlush()
        let c = MailboxCoordinator(store: s, flush: flush)
        await c.start()
        await c.select(.thread("t1"))

        async let running: Void = c.toggleStar(.thread("t1"))
        try await awaitFlushStart(flush)
        let midFlight = c.reading.messages.map(\.isStarred)   // flush is parked; nothing has landed
        await flush.release()
        _ = await running

        XCTAssertEqual(midFlight, [false, true],
                       "the pane waited for the network instead of applying optimistically")
    }

    func testTheChangeIsQueuedAndFlushedToGmail() async throws {
        let s = try await store()
        let flush = FakeFlush()
        let c = MailboxCoordinator(store: s, flush: flush)
        await c.start()
        await c.reading.load(.thread("t1"), accounts: [Account.migratedID])   // the star is drawn inside the open conversation

        await c.toggleStarInOpenConversation(messageID: "m1", accountId: Account.migratedID)

        let pending = try await s.pendingMutations()
        XCTAssertEqual(pending.count, 1)
        XCTAssertEqual(pending.first?.messageId, "m1")
        XCTAssertEqual(pending.first?.addLabelIDs, ["STARRED"])
        let flushes = await flush.flushes
        XCTAssertEqual(flushes, 1)
    }
}
