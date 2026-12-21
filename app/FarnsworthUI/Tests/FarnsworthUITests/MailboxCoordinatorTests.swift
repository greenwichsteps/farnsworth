import XCTest
@testable import FarnsworthUI
import MailStore

/// Test double for the GRE-377 body-fetch seam: records which messages were fetched and simulates a
/// real `BodyFetcher` by writing the body into the store. File-scope so both this suite and
/// `ComposeModelTests` (same target) can use it.
final class FakeBodyFetch: BodyFetching, @unchecked Sendable {
    let store: MailStore
    let content: String
    /// Behind a lock: an open fetches a conversation's bodies concurrently, so appends race without it.
    private let lock = NSLock()
    private var _fetchedIDs: [String] = []
    var fetchedIDs: [String] { lock.withLock { _fetchedIDs } }
    init(store: MailStore, content: String) { self.store = store; self.content = content }
    func fetchBody(messageID: String, accountId: String) async {
        lock.withLock { _fetchedIDs.append(messageID) }
        try? await store.setBody(MessageBody(messageId: messageID, html: nil, plain: content), messageID: messageID)
    }
}

/// Holds each fetch open for `delay` and records the most that were in flight at once, so a test can
/// tell a concurrent open from a serial one (All Mail, 2026-09-29).
final class ConcurrencyBodyFetch: BodyFetching, @unchecked Sendable {
    let store: MailStore
    let delay: Duration
    private let lock = NSLock()
    private var inFlight = 0
    private var _peak = 0
    private var _fetched: Set<String> = []
    var peak: Int { lock.withLock { _peak } }
    var fetched: Set<String> { lock.withLock { _fetched } }
    init(store: MailStore, delay: Duration) { self.store = store; self.delay = delay }
    func fetchBody(messageID: String, accountId: String) async {
        lock.withLock { inFlight += 1; _peak = max(_peak, inFlight); _fetched.insert(messageID) }
        try? await Task.sleep(for: delay)
        try? await store.setBody(MessageBody(messageId: messageID, html: nil, plain: "body \(messageID)"),
                                 messageID: messageID)
        lock.withLock { inFlight -= 1 }
    }
}

actor TestSync: MailSyncing {
    private(set) var deltaCount = 0
    private var cont: CheckedContinuation<Void, Never>?
    private var gated: Bool
    init(gated: Bool = false) { self.gated = gated }
    func initialSync(accounts: [String], onProgress: (@Sendable (Int, Int) -> Void)?) async -> [AccountSyncFailure] { [] }
    func delta() async -> [AccountSyncFailure] {
        deltaCount += 1
        // `release()` may arrive BEFORE the gate is reached, in which case there is no continuation
        // to resume and the delta would hang forever. Recording the release instead makes the two
        // order-independent, so a test does not have to guess how many `Task.yield()`s it takes for
        // the other task to get here.
        guard gated else { return [] }
        if releaseRequested { releaseRequested = false; return [] }
        await withCheckedContinuation { cont = $0 }
        return []
    }
    private var releaseRequested = false
    /// GRE-485: which sync paths list labels is the whole point, so the double counts it.
    private(set) var labelReconciles = 0
    func reconcileLabels() async -> [AccountSyncFailure] { labelReconciles += 1 ; return [] }
    func release() {
        if let cont { cont.resume(); self.cont = nil } else { releaseRequested = true }
    }
    /// Stop gating entirely, for a test that runs another sync after the gated one. Without it the
    /// next `delta()` parks on a continuation nobody is left to resume.
    func ungate() { gated = false; release() }
    func count() -> Int { deltaCount }
    func labelCount() -> Int { labelReconciles }
}

@MainActor
final class MailboxCoordinatorTests: XCTestCase {
    private func seeded() async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertLabels([Label(id: "INBOX", name: "INBOX", type: "system")])
        try await s.upsertThreads([Thread(id: "t1")])
        try await s.upsertMessages([Message(id: "m1", threadId: "t1", sender: "a@x.com",
                                            subject: "S", snippet: "hi",
                                            internalDate: Date(timeIntervalSince1970: 1))])
        try await s.upsertMessageLabels([MessageLabel(messageId: "m1", labelId: "INBOX")])
        try await s.setBody(MessageBody(messageId: "m1", html: nil, plain: "body"), messageID: "m1")
        return s
    }

    func testStartLoadsSidebarAndSelectsInbox() async throws {
        let c = MailboxCoordinator(store: try await seeded())
        await c.start()
        XCTAssertFalse(c.sidebar.sections.isEmpty)
        XCTAssertEqual(c.selection, .systemLabel(id: "INBOX", name: "Inbox"))
        XCTAssertEqual(c.list.rows.first?.id, .thread("t1"))
    }

    /// 2026-12-05 (founder): after 19 hours running, Sent read 663 ms off disk again: the launch warm-up
    /// had been pushed out of memory. Waking warms the big mailboxes again; going to sleep does not.
    func testWakingWarmsTheBigMailboxesAgain() async throws {
        let c = MailboxCoordinator(store: try await seeded())
        await c.start()
        let launch = try XCTUnwrap(c.warming)
        _ = await launch.value
        c.syncAsleep(true)
        XCTAssertEqual(c.warming, launch, "going to sleep warmed")
        c.syncAsleep(false)
        let wake = try XCTUnwrap(c.warming)
        XCTAssertNotEqual(wake, launch, "waking did not warm")
        let read = await wake.value
        XCTAssertEqual(read, 5, "Sent, Important, Starred, Drafts and All Mail, not the Inbox on screen")
    }

    /// The mini never sleeps, so a wake never comes there: the warm-up also repeats every hour, and
    /// skips an hour spent asleep (waking does its own).
    func testTheWarmUpRepeatsHourlyButNotWhileAsleep() async throws {
        let c = MailboxCoordinator(store: try await seeded())
        await c.start()
        _ = await c.warming?.value
        var waits: [Duration] = []
        var hour = 0
        await c.runRewarm(sleep: { d in
            waits.append(d); hour += 1
            switch hour {
            case 1: return true                                   // an hour awake: warms
            case 2: c.syncAsleep(true); return true               // asleep through the hour: skipped
            default: return false                                 // the window closed
            }
        })
        XCTAssertEqual(waits, Array(repeating: MailboxCoordinator.rewarmInterval, count: 3), "two hours, then the wait the close ended")
        XCTAssertEqual(MailboxCoordinator.rewarmInterval, .seconds(3600))
        XCTAssertEqual(c.rewarmCount, 1, "warmed once: the awake hour, not the asleep one")
    }

    /// A wake before the window has started (nothing loaded yet) leaves the warm-up to `start`.
    func testWakingBeforeStartWarmsNothing() async throws {
        let c = MailboxCoordinator(store: try await seeded())
        c.syncAsleep(true)
        c.syncAsleep(false)
        XCTAssertNil(c.warming)
    }

    func testSelectingThreadLoadsReadingPane() async throws {
        let c = MailboxCoordinator(store: try await seeded())
        await c.start()
        await c.select(.thread("t1"))
        XCTAssertEqual(c.selectedTarget, .thread("t1"))
        guard case .plain(let visible, _) = c.reading.messages.first?.body else {
            return XCTFail("expected plain body")
        }
        XCTAssertEqual(visible, "body")
    }

    /// The List binding calls the SYNCHRONOUS `selectFromList` so the selected id flips in the SAME
    /// runloop turn as the click (and thus the native selection background). If it were deferred into
    /// the async load Task, the row text would lag the blue background by a frame (grey->white flicker,
    /// GRE-397). Asserting immediately after the (non-awaited) call proves the flip is synchronous.
    func testSelectFromListFlipsSelectionSynchronously() async throws {
        let c = MailboxCoordinator(store: try await seeded())
        await c.start()
        XCTAssertNil(c.selectedTarget)
        c.selectFromList(.thread("t1"))   // NOT awaited — the flip must already have happened
        XCTAssertEqual(c.selectedTarget, .thread("t1"),
                       "selection must flip synchronously with the click, before the async content load")
    }

    /// A message with no cached body (message_body empty — the GRE-377 condition, since the app never
    /// synced bodies): opening the thread must fetch it on demand so the reading pane isn't blank.
    private func seededNoBody() async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertLabels([Label(id: "INBOX", name: "INBOX", type: "system")])
        try await s.upsertThreads([Thread(id: "t1")])
        try await s.upsertMessages([Message(id: "m1", threadId: "t1", sender: "a@x.com",
                                            subject: "S", snippet: "hi", internalDate: Date(timeIntervalSince1970: 1))])
        try await s.upsertMessageLabels([MessageLabel(messageId: "m1", labelId: "INBOX")])
        return s   // deliberately NO setBody
    }

    func testSelectFetchesMissingBodyOnOpen() async throws {
        let store = try await seededNoBody()
        let fake = FakeBodyFetch(store: store, content: "FETCHED")
        let c = MailboxCoordinator(store: store, bodyFetch: fake)
        await c.start()
        await c.select(.thread("t1"))
        XCTAssertEqual(fake.fetchedIDs, ["m1"], "opening a thread must fetch bodies missing locally")
        guard case .plain(let visible, _) = c.reading.messages.first?.body else { return XCTFail("expected plain body") }
        XCTAssertEqual(visible, "FETCHED")
    }

    /// All Mail (founder, 2026-09-29): a conversation never opened before fetched its bodies one after
    /// another, ~150 ms of Gmail round trip apiece, 1.2 s for six messages. They now overlap, capped.
    func testOpeningFetchesAConversationsMissingBodiesConcurrentlyWithinTheCap() async throws {
        let s = try MailStore()
        try await s.upsertLabels([Label(id: "INBOX", name: "INBOX", type: "system")])
        try await s.upsertThreads([Thread(id: "t1")])
        let ids = (1...6).map { "m\($0)" }
        try await s.upsertMessages(ids.enumerated().map { i, id in
            Message(id: id, threadId: "t1", sender: "a@x.com", subject: "S", snippet: "hi",
                    internalDate: Date(timeIntervalSince1970: Double(i + 1)))
        })
        try await s.upsertMessageLabels(ids.map { MessageLabel(messageId: $0, labelId: "INBOX") })
        let fetch = ConcurrencyBodyFetch(store: s, delay: .milliseconds(50))
        let c = MailboxCoordinator(store: s, bodyFetch: fetch)
        await c.start()
        await c.select(.thread("t1"))

        XCTAssertEqual(fetch.fetched, Set(ids), "every missing body is fetched")
        XCTAssertGreaterThan(fetch.peak, 1, "the fetches overlap rather than running one after another")
        XCTAssertLessThanOrEqual(fetch.peak, MailboxCoordinator.maxConcurrentBodyFetches)
        // The pane loads after the LAST fetch, so every message shows its fetched body.
        XCTAssertEqual(c.reading.messages.count, 6)
        for m in c.reading.messages {
            guard case .plain(let text, _) = m.body else { return XCTFail("\(m.id) has no fetched body") }
            XCTAssertEqual(text, "body \(m.id)")
        }
    }

    func testSelectSkipsFetchWhenBodyCached() async throws {
        let store = try await seeded()   // seeds body "body"
        let fake = FakeBodyFetch(store: store, content: "SHOULD-NOT-FETCH")
        let c = MailboxCoordinator(store: store, bodyFetch: fake)
        await c.start()
        await c.select(.thread("t1"))
        XCTAssertEqual(fake.fetchedIDs, [], "a cached body must not be re-fetched (local-first)")
        guard case .plain(let visible, _) = c.reading.messages.first?.body else { return XCTFail("expected plain body") }
        XCTAssertEqual(visible, "body")
    }

    func testSelectingMailboxReloadsListAndClearsReading() async throws {
        let c = MailboxCoordinator(store: try await seeded())
        await c.start()
        await c.select(.thread("t1"))
        XCTAssertFalse(c.reading.messages.isEmpty)

        await c.select(item: .systemLabel(id: "INBOX", name: "Inbox"))
        XCTAssertTrue(c.reading.messages.isEmpty)      // reading cleared on mailbox switch
        XCTAssertNil(c.selectedTarget)
    }

    func testSyncNowCallsDelta() async throws {
        let sync = TestSync()
        let c = MailboxCoordinator(store: try await seeded(), sync: sync)
        await c.start()
        await c.syncNow(reconcilingLabels: false)
        let n = await sync.count()
        XCTAssertEqual(n, 1)
        XCTAssertFalse(c.isSyncing)   // false after
    }

    /// Which sync paths list labels is the decision GRE-485 turns on, so it is pinned rather than
    /// left to a default. The background tick runs every 15s while focused; listing labels there buys
    /// nothing, because labels change maybe weekly.
    func testTheBackgroundSyncDoesNotListLabels() async throws {
        let sync = TestSync()
        let c = MailboxCoordinator(store: try await seeded(), sync: sync)
        await c.start()

        await c.syncNow(reconcilingLabels: false)

        let labels = await sync.labelCount()
        XCTAssertEqual(labels, 0)
        let deltas = await sync.count()
        XCTAssertEqual(deltas, 1, "and it still ran the delta it exists for")
    }

    /// The explicit Synchronize Accounts, and launch. Before GRE-485 this path skipped labels, so a
    /// label made in Gmail web had nothing in the app that would fetch it.
    func testTheExplicitSyncListsLabels() async throws {
        let sync = TestSync()
        let c = MailboxCoordinator(store: try await seeded(), sync: sync)
        await c.start()

        await c.syncNow(reconcilingLabels: true)

        let labels = await sync.labelCount()
        XCTAssertEqual(labels, 1)
    }

    func testSyncNowReloadsCurrentList() async throws {
        let store = try await seeded()               // INBOX has t1
        let c = MailboxCoordinator(store: store, sync: TestSync())
        await c.start()
        XCTAssertEqual(c.list.rows.count, 1)
        // A new INBOX thread arrives in the store AFTER the initial load (simulating a delta result).
        try await store.upsertThreads([Thread(id: "t2")])
        try await store.upsertMessages([Message(id: "m2", threadId: "t2", sender: "b@x.com",
                                                subject: "New", snippet: "hi",
                                                internalDate: Date(timeIntervalSince1970: 2))])
        try await store.upsertMessageLabels([MessageLabel(messageId: "m2", labelId: "INBOX")])
        XCTAssertEqual(c.list.rows.count, 1)          // not reloaded yet
        await c.syncNow(reconcilingLabels: false)
        XCTAssertEqual(c.list.rows.count, 2)          // syncNow reloaded the list from the store
    }

    func testSyncNowGuardCoalescesConcurrentCalls() async throws {
        let sync = TestSync(gated: true)
        let c = MailboxCoordinator(store: try await seeded(), sync: sync)
        await c.start()
        async let first: Void = c.syncNow(reconcilingLabels: false)           // enters delta(), suspends on the gate; isSyncing == true
        // Wait until `first` is AT the gate, as `testAReconcileAskedForDuringASyncIsNotCoalescedAway`
        // does. One `Task.yield()` usually sufficed and sometimes did not (a fresh test process,
        // 2026-09-29): then THIS call took the gate, and the test waited forever on a release that
        // comes after it. Bounded so a regression fails rather than hangs.
        var waited = 0
        while await sync.count() == 0, waited < 2000 {
            try? await Task.sleep(for: .milliseconds(1)); waited += 1
        }
        let reached = await sync.count()
        XCTAssertEqual(reached, 1, "the first sync never reached the gate")
        await c.syncNow(reconcilingLabels: false)                             // guard: isSyncing == true -> returns immediately, no delta
        await sync.release()                          // let the first delta finish
        await first
        let n = await sync.count()
        XCTAssertEqual(n, 1)                          // delta ran once despite two syncNow calls
    }

    func testSelectingInboxThreadStillOpensReadingPane() async throws {
        let c = MailboxCoordinator(store: try await seeded())
        await c.start()
        await c.select(.thread("t1"))
        XCTAssertEqual(c.selectedTarget, .thread("t1"))            // unchanged for non-Drafts mailboxes
        XCTAssertNil(c.composeIntent)
    }

    func testSyncNowFlushesOutbox() async throws {
        final class CountingOutbox: Outboxing, @unchecked Sendable {
            var flushes = 0
            func enqueue(to: String, cc: String, bcc: String, subject: String, text: String?, html: String?, attachments: [ComposeAttachment], inReplyTo: String?, references: [String], threadId: String?, sendAfter: Date?, from: String?, accountId: String) async throws -> String { "" }
            func enqueueExistingDraft(draftId: String, threadId: String?, toSummary: String, subject: String, sendAfter: Date?, accountId: String) async throws -> String { "" }
            func flush() async -> [AccountSyncFailure] { flushes += 1; return [] }
            func flushIgnoringHolds() async -> [AccountSyncFailure] { [] }
            func retry(id: String) async {}
            func cancel(id: String) async {}
            func undo(id: String) async -> Bool { false }
            func entries(accounts: Set<String>) async -> [OutboxUIEntry] { [] }
        }
        let ob = CountingOutbox()
        let c = MailboxCoordinator(store: try await seeded(), outbox: ob)
        await c.syncNow(reconcilingLabels: false)
        XCTAssertEqual(ob.flushes, 1)
    }

    /// GRE-448 §7.2: opening a single message fetches that message's body, not its whole thread's. Fails
    /// if `fetchMissingBodies` walks the thread for a `.message` target.
    func testOpeningAMessageFetchesOnlyThatMessagesBody() async throws {
        let store = try await seededNoBody()   // t1 holds m1, with no body
        try await store.upsertMessages([Message(id: "m2", threadId: "t1", sender: "b@x.com", subject: "S",
                                                snippet: "hey", internalDate: Date(timeIntervalSince1970: 2))])
        try await store.upsertMessageLabels([MessageLabel(messageId: "m2", labelId: "INBOX")])
        let fake = FakeBodyFetch(store: store, content: "FETCHED")
        let c = MailboxCoordinator(store: store, bodyFetch: fake)
        await c.start()

        await c.select(.message("m2"))

        XCTAssertEqual(c.selectedTarget, .message("m2"))
        XCTAssertEqual(fake.fetchedIDs, ["m2"], "m1 is not on screen, so its body is not fetched")
        XCTAssertEqual(c.reading.messages.map(\.id), ["m2"])
    }

    // MARK: - GRE-453: a thread holding two drafts

    /// Stands in for the live `BodyFetcher` after GRE-188: every fetch saves the body and marks it checked.
    final class CheckingBodyFetch: BodyFetching, @unchecked Sendable {
        let store: MailStore
        private let lock = NSLock()
        private var _fetchedIDs: [String] = []
        var fetchedIDs: [String] { lock.withLock { _fetchedIDs } }
        init(store: MailStore) { self.store = store }
        func fetchBody(messageID: String, accountId: String) async {
            lock.withLock { _fetchedIDs.append(messageID) }
            try? await store.setBody(MessageBody(messageId: messageID, html: "<img src=\"cid:logo\">",
                                                 inlineImagesCheckedAt: Date()), messageID: messageID)
        }
    }

    /// GRE-188 §5.2, the catch-up rule. A body cached before GRE-188 embeds `cid:` images it never saved,
    /// so opening it fetches once more; that fetch marks it checked, so opening it again does not. Fails
    /// if the open flow still skips every cached body, or if it refetches a checked one.
    func testACachedBodyWithCIDImagesIsFetchedOnceMoreOnOpenAndNotAgain() async throws {
        let store = try await seededNoBody()
        try await store.setBody(MessageBody(messageId: "m1", html: "<img src=\"cid:logo\">"), messageID: "m1")
        let fetch = CheckingBodyFetch(store: store)
        let c = MailboxCoordinator(store: store, bodyFetch: fetch)
        await c.start()

        await c.select(.thread("t1"))
        await c.select(.thread("t1"))

        XCTAssertEqual(fetch.fetchedIDs, ["m1"])
    }

    /// The other side of the rule: a cached body with no `cid:`, or one already checked, is not refetched.
    /// A guard: it passes before the change and fails if the rule ignores `inlineImagesCheckedAt`.
    func testACachedBodyWithoutCIDOrAlreadyCheckedIsNotFetched() async throws {
        let store = try await seededNoBody()
        try await store.upsertMessages([Message(id: "m2", threadId: "t1", sender: "b@x.com", subject: "S",
                                                snippet: "hey", internalDate: Date(timeIntervalSince1970: 2))])
        try await store.setBody(MessageBody(messageId: "m1", html: "<p>no images</p>"), messageID: "m1")
        try await store.setBody(MessageBody(messageId: "m2", html: "<img src=\"cid:quoted-logo\">",
                                            inlineImagesCheckedAt: Date(timeIntervalSince1970: 5)), messageID: "m2")
        let fetch = CheckingBodyFetch(store: store)
        let c = MailboxCoordinator(store: store, bodyFetch: fetch)
        await c.start()

        await c.select(.thread("t1"))

        XCTAssertEqual(fetch.fetchedIDs, [])
    }

    /// GRE-382 catch-up: a recent body cached before invitations were kept (`calendarCheckedAt` NIL) is
    /// fetched once more on open; an old one (over 60 days) is past and costs no Gmail call; a checked one
    /// is not fetched again. Fails if the open flow ignores `needsCalendarCheck`.
    func testARecentBodyNeverCheckedForAnInviteIsFetchedAndAnOldOrCheckedOneIsNot() async throws {
        let store = try await seededNoBody()
        let now = Date()
        try await store.upsertMessages([
            Message(id: "m2", threadId: "t1", sender: "b@x.com", subject: "S", snippet: "old",
                    internalDate: now.addingTimeInterval(-61 * 86_400)),
            Message(id: "m3", threadId: "t1", sender: "c@x.com", subject: "S", snippet: "checked",
                    internalDate: now.addingTimeInterval(-86_400)),
        ])
        // m1 (from seededNoBody) is re-dated to be recent.
        var m1 = try await store.message(id: "m1", accountId: Account.migratedID)
        m1?.internalDate = now.addingTimeInterval(-3_600)
        try await store.upsertMessages([m1!])
        for id in ["m1", "m2"] { try await store.setBody(MessageBody(messageId: id, html: "<p>x</p>"), messageID: id) }
        try await store.setBody(MessageBody(messageId: "m3", html: "<p>x</p>", calendarCheckedAt: now), messageID: "m3")
        let fetch = CheckingBodyFetch(store: store)
        let c = MailboxCoordinator(store: store, bodyFetch: fetch)
        await c.start()

        await c.select(.thread("t1"))

        XCTAssertEqual(fetch.fetchedIDs, ["m1"])
    }
}

// MARK: - GRE-479: a Drafts row opens its conversation like every other mailbox

extension MailboxCoordinatorTests {
    /// The behaviour change. GRE-296 routed a Drafts click straight to compose, because at the time a
    /// draft in the reading pane rendered as an ordinary message with nothing to act on. GRE-468 gave it
    /// a Draft chip that reopens compose and GRE-476 gave it a trash, so the conversation became a
    /// useful place to land, and the founder found the routing was hiding the thread they were replying
    /// TO (founder decision 2026-09-18: land in the conversation, always).
    /// Founder, 2026-11-03: a draft took two clicks to open. A double-click on a row holding one draft
    /// opens it in compose; the single click above still only opens the pane.
    func testADoubleClickOnADraftsRowOpensItsDraftInCompose() async throws {
        let s = try MailStore()
        try await s.upsertLabels([Label(id: "DRAFT", name: "Drafts", type: "system"),
                                  Label(id: "INBOX", name: "Inbox", type: "system")])
        try await s.upsertThreads([Thread(id: "dT"), Thread(id: "t2")])
        try await s.upsertMessages([
            Message(id: "orig", threadId: "dT", sender: "a@b.com", subject: "Hello", internalDate: Date(timeIntervalSince1970: 1)),
            Message(id: "dM", threadId: "dT", sender: "me@x.com", subject: "Re: Hello", internalDate: Date(timeIntervalSince1970: 2)),
            Message(id: "plain", threadId: "t2", sender: "a@b.com", subject: "Hi", internalDate: Date(timeIntervalSince1970: 3)),
        ])
        try await s.upsertMessageLabels([MessageLabel(messageId: "orig", labelId: "INBOX"),
                                         MessageLabel(messageId: "dM", labelId: "DRAFT"),
                                         MessageLabel(messageId: "plain", labelId: "INBOX")])
        let c = MailboxCoordinator(store: s)
        await c.start()
        await c.select(item: .systemLabel(id: "DRAFT", name: "Drafts"))
        await c.openPrimaryAction([.thread("dT")])
        XCTAssertEqual(c.composeIntent, .editDraft(messageID: "dM", accountId: Account.migratedID),
                       "the draft, never the message it answers")

        c.composeIntent = nil
        await c.select(item: .systemLabel(id: "INBOX", name: "Inbox"))
        await c.openPrimaryAction([.thread("t2")])
        XCTAssertNil(c.composeIntent, "a row with no draft: nothing")
    }

    func testADraftsRowOpensTheReadingPaneNotCompose() async throws {
        let s = try MailStore()
        try await s.upsertLabels([Label(id: "DRAFT", name: "Drafts", type: "system"),
                                  Label(id: "INBOX", name: "Inbox", type: "system")])
        try await s.upsertThreads([Thread(id: "dT")])
        try await s.upsertMessages([
            Message(id: "orig", threadId: "dT", sender: "a@b.com", subject: "Hello",
                    internalDate: Date(timeIntervalSince1970: 1)),
            Message(id: "dM", threadId: "dT", sender: "me@x.com", subject: "Re: Hello",
                    internalDate: Date(timeIntervalSince1970: 2)),
        ])
        try await s.upsertMessageLabels([MessageLabel(messageId: "orig", labelId: "INBOX"),
                                         MessageLabel(messageId: "dM", labelId: "DRAFT")])
        let c = MailboxCoordinator(store: s)
        await c.start()
        await c.select(item: .systemLabel(id: "DRAFT", name: "Drafts"))

        await c.select(.thread("dT"))

        XCTAssertNil(c.composeIntent, "the click no longer presents compose")
        XCTAssertEqual(c.selectedTarget, .thread("dT"))
        XCTAssertEqual(c.reading.messages.map(\.id), ["orig", "dM"],
                       "and the conversation shows the message being replied to, which was the point")
    }

    /// A thread that is ONLY a draft still opens in the pane rather than compose. The founder chose
    /// consistency knowing it costs a second click to resume (the draft's own row opens compose), so
    /// this pins the trade rather than leaving it to drift back.
    func testAStandaloneDraftAlsoOpensTheReadingPane() async throws {
        let s = try MailStore()
        try await s.upsertLabels([Label(id: "DRAFT", name: "Drafts", type: "system")])
        try await s.upsertThreads([Thread(id: "dT")])
        try await s.upsertMessages([Message(id: "dM", threadId: "dT", sender: "me@x.com", subject: "Draft")])
        try await s.upsertMessageLabels([MessageLabel(messageId: "dM", labelId: "DRAFT")])
        let c = MailboxCoordinator(store: s)
        await c.start()
        await c.select(item: .systemLabel(id: "DRAFT", name: "Drafts"))

        await c.select(.thread("dT"))

        XCTAssertNil(c.composeIntent)
        XCTAssertEqual(c.reading.messages.map(\.id), ["dM"])
    }

    /// Message mode too: with threading off a Drafts row IS one draft message, and it now renders in the
    /// pane instead of presenting compose.
    func testADraftMessageRowOpensTheReadingPaneInMessageMode() async throws {
        let s = try MailStore()
        try await s.upsertLabels([Label(id: "DRAFT", name: "Drafts", type: "system")])
        try await s.upsertThreads([Thread(id: "dT")])
        try await s.upsertMessages([Message(id: "dM", threadId: "dT", sender: "me@x.com", subject: "Draft")])
        try await s.upsertMessageLabels([MessageLabel(messageId: "dM", labelId: "DRAFT")])
        let c = MailboxCoordinator(store: s)
        await c.start()
        await c.setListMode(.messages)
        await c.select(item: .systemLabel(id: "DRAFT", name: "Drafts"))

        await c.select(.message("dM"))

        XCTAssertNil(c.composeIntent)
        XCTAssertEqual(c.selectedTarget, .message("dM"))
        XCTAssertEqual(c.reading.messages.map(\.id), ["dM"])
    }

    /// GRE-453's guarantee has to survive the routing it was built for. A thread holding two drafts used
    /// to resolve to the newest on click; now every draft is its own row in the conversation, each
    /// opening compose on its own message id, so BOTH are reachable rather than one being picked.
    func testAThreadWithTwoDraftsShowsBothAsSeparateRows() async throws {
        let s = try MailStore()
        try await s.upsertLabels([Label(id: "DRAFT", name: "Drafts", type: "system")])
        try await s.upsertThreads([Thread(id: "dT")])
        try await s.upsertMessages([
            Message(id: "olderDraftZ", threadId: "dT", sender: "me@x.com", subject: "Older",
                    internalDate: Date(timeIntervalSince1970: 1)),
            Message(id: "newerDraftA", threadId: "dT", sender: "me@x.com", subject: "Newer",
                    internalDate: Date(timeIntervalSince1970: 2)),
        ])
        try await s.upsertMessageLabels([MessageLabel(messageId: "olderDraftZ", labelId: "DRAFT"),
                                         MessageLabel(messageId: "newerDraftA", labelId: "DRAFT")])
        let c = MailboxCoordinator(store: s)
        await c.start()
        await c.select(item: .systemLabel(id: "DRAFT", name: "Drafts"))

        await c.select(.thread("dT"))

        XCTAssertEqual(c.reading.messages.map(\.id), ["olderDraftZ", "newerDraftA"])
        XCTAssertTrue(c.reading.messages.allSatisfy(\.isDraft))
    }

    /// The `isSyncing` guard coalesces calls, which is right for a delta (the in-flight sync covers
    /// it) and wrong for a label reconcile: the sync in flight may be a poll that does not list
    /// labels, so the ask would simply be lost. Becoming active while a 15s poll is running is the
    /// everyday way that happens (review M7).
    func testAReconcileAskedForDuringASyncIsNotCoalescedAway() async throws {
        let sync = TestSync(gated: true)
        let c = MailboxCoordinator(store: try await seeded(), sync: sync)
        await c.start()

        let poll = Task { await c.syncNow(reconcilingLabels: false) }   // in flight, lists no labels
        // A real sleep rather than `Task.yield()`: both tasks are on the MainActor, and a yield loop
        // here does not reliably hand it over. Bounded so a regression fails rather than hangs.
        var waited = 0
        while await sync.count() == 0, waited < 2000 {
            try? await Task.sleep(for: .milliseconds(1)); waited += 1
        }
        let reached = await sync.count()
        XCTAssertEqual(reached, 1, "the first sync never reached the gate")

        await c.syncNow(reconcilingLabels: true)                        // dropped by the guard
        await sync.ungate()
        await poll.value

        await c.syncNow(reconcilingLabels: false)                       // the next sync, whatever kind

        let labels = await sync.labelCount()
        XCTAssertEqual(labels, 1, "the reconcile was coalesced away and never ran")
    }

    /// GRE-472. The "one chance at focus" has to outlive `MailListView`, which `RootView` destroys and
    /// re-creates when the content column switches to the Outbox and back, taking any `@State` with
    /// it. A fresh policy would take focus a second time, out of the sidebar the user had just
    /// clicked: verbatim what the policy exists to prevent (review I2).
    func testTheListTakesKeyboardFocusOnceForTheWholeSession() async throws {
        let c = MailboxCoordinator(store: try await seeded(), sync: TestSync())
        await c.start()

        XCTAssertTrue(c.shouldTakeListFocus(rowCount: 3))

        XCTAssertFalse(c.shouldTakeListFocus(rowCount: 3),
                       "a re-created message list stole focus back from wherever the user had put it")
    }

    /// GRE-472. The list-focus request belongs to the MENU call sites, not to `select(item:)`, and
    /// this is the test that keeps it there. The sidebar's own click path calls `select(item:)` too,
    /// after asking for SIDEBAR focus, so a request raised inside it would undo that focus on every
    /// mailbox click: the app would go straight back to arrows-always-drive-the-list, which is the
    /// state the founder reported (2026-09-22).
    func testSelectingAMailboxDoesNotOnItsOwnRequestListFocus() async throws {
        let c = MailboxCoordinator(store: try await seeded(), sync: TestSync())
        await c.start()
        let before = c.listFocusRequests

        await c.select(item: .systemLabel(id: "INBOX", name: "Inbox"))

        XCTAssertEqual(c.listFocusRequests, before,
                       "selecting a mailbox asked for list focus, which a sidebar click would undo")
    }

    /// And the menu path does ask, which is the behaviour itself.
    func testAMenuJumpAsksForListFocus() async throws {
        let c = MailboxCoordinator(store: try await seeded(), sync: TestSync())
        await c.start()
        let before = c.listFocusRequests

        c.requestListFocus()

        XCTAssertEqual(c.listFocusRequests, before + 1)
    }
}

/// A sync whose answer CHANGES between calls (GRE-205). A double with a fixed answer cannot test
/// clearing at all, which is how the first version of `testASuccessfulSyncClearsAPreviousFailure`
/// came to assert against a second, freshly built coordinator whose failures were empty to begin
/// with — vacuous, and it is the test that should have caught the record-never-clear defect.
private actor ScriptedSync: MailSyncing {
    private var script: [[AccountSyncFailure]]
    private(set) var calls = 0
    init(_ script: [[AccountSyncFailure]]) { self.script = script }
    func initialSync(accounts: [String], onProgress: (@Sendable (Int, Int) -> Void)?) async -> [AccountSyncFailure] { [] }
    func delta() async -> [AccountSyncFailure] {
        defer { calls += 1 }
        return calls < script.count ? script[calls] : (script.last ?? [])
    }
    func reconcileLabels() async -> [AccountSyncFailure] { [] }
}

final class PerAccountSyncFailureTests: XCTestCase {
    private func store() async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertAccount(Account(id: "second", email: "b@example.com", sortIndex: 1))
        return s
    }

    private var oneFailure: AccountSyncFailure {
        AccountSyncFailure(accountId: "second", email: "b@example.com",
                           message: "Farnsworth could not reach this account.")
    }

    /// One account's expired token must be reportable AS that account's. Swallowed with `try?`, as it
    /// was, the only thing the UI could say is "sync failed" — which is not true when the other
    /// account synced fine, and sends the user to fix the wrong thing.
    func testAFailingAccountIsRecordedWithItsAddress() async throws {
        let c = await MailboxCoordinator(store: try await store(), sync: ScriptedSync([[oneFailure]]))

        await c.syncNow(reconcilingLabels: false)

        let reported = await c.syncFailures
        XCTAssertEqual(reported, [oneFailure])
        XCTAssertEqual(reported.first?.accountLabel, "b@example.com",
                       "the message would name an opaque id instead of the mailbox")
    }

    /// **The one that caught a real defect, once it was written to be able to.** The same coordinator
    /// syncs twice: the first fails, the second is clean. A report that outlives its problem is worse
    /// than none — a single blip on a 15s tick would otherwise name that account until the process
    /// died.
    func testASuccessfulSyncClearsAPreviousFailure() async throws {
        let c = await MailboxCoordinator(store: try await store(),
                                         sync: ScriptedSync([[oneFailure], []]))

        await c.syncNow(reconcilingLabels: false)
        let afterFailure = await c.syncFailures
        XCTAssertEqual(afterFailure, [oneFailure], "the fixture did not actually record a failure")

        await c.syncNow(reconcilingLabels: false)

        let afterSuccess = await c.syncFailures
        XCTAssertTrue(afterSuccess.isEmpty, "a clean sync left the previous failure reported")
    }

    /// An account with no address yet still has to be nameable, or the message reads as a crash.
    func testAnAccountWithNoAddressStillHasALabel() {
        XCTAssertEqual(AccountSyncFailure(accountId: "x", email: nil, message: "boom").accountLabel,
                       "an account")
        // And the enumeration failure, which is about no account at all.
        XCTAssertEqual(AccountSyncFailure(accountId: nil, email: nil, message: "boom").accountLabel,
                       "an account")
    }

    // MARK: task 11 -- a fixture that can actually be triaged (archive needs a thread to act on).

    private func triageStore() async throws -> MailStore {
        let s = try await store()
        try await s.upsertLabels([Label(id: "INBOX", name: "INBOX", type: "system")])
        try await s.upsertThreads([Thread(id: "t1")])
        try await s.upsertMessages([Message(id: "m1", threadId: "t1", sender: "a@b.com",
                                            subject: "S", internalDate: Date(timeIntervalSince1970: 1))])
        try await s.upsertMessageLabels([MessageLabel(messageId: "m1", labelId: "INBOX")])
        return s
    }

    private struct FailingFlush: MutationFlushing {
        let failure: AccountSyncFailure
        func flush() async -> FlushOutcome { FlushOutcome(failures: [failure]) }
    }

    /// The mutation-verify subject for task 11: a flush that never reaches an account must be
    /// REPORTED, exactly like a failed sync. Dropping `FlushOutcome.failures` on the floor (returning
    /// them but never merging into `syncFailures`) must fail this test.
    func testAFlushFailureIsMergedIntoSyncFailures() async throws {
        let c = await MailboxCoordinator(store: try await triageStore(), flush: FailingFlush(failure: oneFailure))
        await c.start()

        await c.archive(.thread("t1"))

        let reported = await c.syncFailures
        XCTAssertEqual(reported, [oneFailure], "a flush failure never reached syncFailures")
    }

    private struct FailingOutbox: Outboxing {
        let failure: AccountSyncFailure
        func enqueue(to: String, cc: String, bcc: String, subject: String, text: String?, html: String?,
                    attachments: [ComposeAttachment], inReplyTo: String?, references: [String],
                    threadId: String?, sendAfter: Date?, from: String?, accountId: String) async throws -> String { "" }
        func enqueueExistingDraft(draftId: String, threadId: String?, toSummary: String, subject: String,
                                  sendAfter: Date?, accountId: String) async throws -> String { "" }
        func flush() async -> [AccountSyncFailure] { [failure] }
        func flushIgnoringHolds() async -> [AccountSyncFailure] { [failure] }
        func retry(id: String) async {}
        func cancel(id: String) async {}
        func undo(id: String) async -> Bool { false }
        func entries(accounts: Set<String>) async -> [OutboxUIEntry] { [] }
    }

    /// An outbox that cannot reach an account's mail must be reported the same way a sync failure is:
    /// otherwise a dead credential silently stops that account's mail from ever going out.
    func testAnOutboxFailureIsMergedIntoSyncFailures() async throws {
        let c = await MailboxCoordinator(store: try await store(), outbox: FailingOutbox(failure: oneFailure))

        await c.syncNow(reconcilingLabels: false)

        let reported = await c.syncFailures
        XCTAssertEqual(reported, [oneFailure], "an outbox failure never reached syncFailures")
    }

    /// A double whose two operations answer INDEPENDENTLY, so a clean delta cannot be mistaken for a
    /// clean reconcile. A single scripted list (as `ScriptedSync` provides) cannot tell these apart,
    /// because it answers every method from the same script.
    private actor IndependentlyScriptedSync: MailSyncing {
        private let deltaResult: [AccountSyncFailure]
        private let reconcileResult: [AccountSyncFailure]
        init(delta: [AccountSyncFailure], reconcile: [AccountSyncFailure]) {
            deltaResult = delta; reconcileResult = reconcile
        }
        func initialSync(accounts: [String], onProgress: (@Sendable (Int, Int) -> Void)?) async -> [AccountSyncFailure] { [] }
        func delta() async -> [AccountSyncFailure] { deltaResult }
        func reconcileLabels() async -> [AccountSyncFailure] { reconcileResult }
    }

    /// The reason the four sources stay in separate slots rather than one shared array (see
    /// `MailboxCoordinator.recomputeSyncFailures`): a reconcile failure and a clean delta happen in the
    /// SAME `syncNow` call when reconciling labels, and the delta's own unconditional replacement must
    /// not erase what reconcile just reported in the same round.
    func testAReconcileFailureSurvivesACleanDeltaInTheSameSync() async throws {
        let sync = IndependentlyScriptedSync(delta: [], reconcile: [oneFailure])
        let c = await MailboxCoordinator(store: try await store(), sync: sync)

        await c.syncNow(reconcilingLabels: true)

        let reported = await c.syncFailures
        XCTAssertEqual(reported, [oneFailure],
                       "a clean delta in the same sync erased the reconcile failure it ran alongside")
    }

    /// A sync whose label reconcile fails offline at first, then succeeds; its delta is always clean.
    private actor ReconcileOfflineOnceSync: MailSyncing {
        private let failure: AccountSyncFailure
        private(set) var reconciles = 0
        init(failure: AccountSyncFailure) { self.failure = failure }
        func initialSync(accounts: [String], onProgress: (@Sendable (Int, Int) -> Void)?) async -> [AccountSyncFailure] { [] }
        func delta() async -> [AccountSyncFailure] { [] }
        func reconcileLabels() async -> [AccountSyncFailure] {
            defer { reconciles += 1 }
            return reconciles == 0 ? [failure] : []
        }
    }

    /// Live on the mini, 2026-12-20: launch's label reconcile failed while the network was stalled, then
    /// every 15 s tick's delta succeeded, yet "Offline." stayed until Wi-Fi went off and on. Only launch,
    /// becoming active and Synchronize reconcile labels, and the reconcile slot is replaced only by its
    /// own next report, so a failed reconcile is still owed: the next tick runs it again.
    func testAFailedReconcileIsRetriedByTheNextTickAndOfflineClears() async throws {
        let offline = AccountSyncFailure(accountId: "second", email: "b@example.com",
                                         message: "The Internet connection appears to be offline.", offline: true)
        let sync = ReconcileOfflineOnceSync(failure: offline)
        let c = await MailboxCoordinator(store: try await store(), sync: sync)

        await c.syncNow(reconcilingLabels: true)
        let during = await c.statusLine
        XCTAssertEqual(during, "Offline.", "sanity: the failed reconcile is reported")

        await c.syncNow(reconcilingLabels: false)   // the 15 s tick, network back

        let reported = await c.syncFailures
        let line = await c.statusLine
        let reconciles = await sync.reconciles
        XCTAssertEqual(reconciles, 2, "a reconcile that failed was not tried again")
        XCTAssertEqual(reported, [], "a stale reconcile failure outlived a clean sync")
        XCTAssertNil(line, "the status bar still said \(line ?? "")")
    }

    /// A hybrid search that could not reach Google says Offline; once a delta reaches that account the
    /// connection is back, and the search's offline report is stale. Its other failures (Gmail refusing
    /// the search) are not the delta's to judge and stay until the next search.
    func testACleanDeltaClearsASearchsOfflineFailureButNotItsOthers() async throws {
        let offline = AccountSyncFailure(accountId: "second", email: "b@example.com",
                                         message: "The Internet connection appears to be offline.", offline: true)
        let c = await MailboxCoordinator(store: try await store(), search: FailingSearch(failure: offline))
        await c.start()
        await c.submitSearch("hello")
        let during = await c.statusLine
        XCTAssertEqual(during, "Offline.", "sanity: the search's failure is reported")

        await c.syncNow(reconcilingLabels: false)

        let cleared = await c.syncFailures
        XCTAssertEqual(cleared, [], "a clean delta left the search's offline failure up")

        let other = await MailboxCoordinator(store: try await store(), search: FailingSearch(failure: oneFailure))
        await other.start()
        await other.submitSearch("hello")
        await other.syncNow(reconcilingLabels: false)
        let kept = await other.syncFailures
        XCTAssertEqual(kept, [oneFailure], "a clean delta cleared a search failure that was not offline")
    }

    /// The transient half of task 11: with nothing more specific to say, the status line -- the same
    /// surface `MailboxStatusBar` already renders in both its homes -- reads the sync-failure sentence.
    func testTheStatusLineFallsBackToASyncFailureWhenNothingElseIsShowing() async throws {
        let c = await MailboxCoordinator(store: try await store(), sync: ScriptedSync([[oneFailure]]))

        await c.syncNow(reconcilingLabels: false)

        let line = await c.statusLine
        XCTAssertEqual(line, "Could not sync b@example.com.")
    }

    /// The fallback is LOWEST priority: an ordinary triage confirmation must still win while it is on
    /// screen, or a background sync tick would blank "Archived" out from under the user mid-read.
    func testAnOrdinaryStatusMessageTakesPriorityOverASyncFailure() async throws {
        let c = await MailboxCoordinator(store: try await triageStore(), sync: ScriptedSync([[oneFailure]]))
        await c.start()
        await c.syncNow(reconcilingLabels: false)

        await c.archive(.thread("t1"))

        let line = await c.statusLine
        XCTAssertEqual(line, "Archived", "a live confirmation must not be pre-empted by the sync-failure fallback")
    }

    private struct FailingSearch: Searching {
        let failure: AccountSyncFailure
        func search(_ query: String, localOnly: Bool, accounts: Set<String>) async throws -> SearchOutcome {
            SearchOutcome(messages: [], failures: [failure])
        }
    }

    /// A search that could not reach an account must be reported the same way a sync, flush or outbox
    /// failure is (GRE-205 fix wave I3): before this, `SearchOutcome.failures` reached nowhere, so one
    /// expired token silently halved an "All Accounts" search with nothing on screen saying so.
    func testASearchFailureIsMergedIntoSyncFailures() async throws {
        let c = await MailboxCoordinator(store: try await store(), search: FailingSearch(failure: oneFailure))
        await c.start()

        await c.submitSearch("hello")

        let reported = await c.syncFailures
        XCTAssertEqual(reported, [oneFailure], "a search failure never reached syncFailures")
    }

    /// A fake shaped like the REAL asymmetry `LiveSearch.search` has: the hybrid (Enter, `localOnly:
    /// false`) branch runs `AccountFanOut` and can fail; the local (as-you-type, `localOnly: true`)
    /// branch never fans out at all, so its `failures` is unconditionally empty. `FailingSearch` above
    /// cannot stand in for this -- it fails regardless of `localOnly`, which is exactly the shape that
    /// let the regression below pass unnoticed.
    private struct SearchThatOnlyFailsOnHybridQueries: Searching {
        let failure: AccountSyncFailure
        func search(_ query: String, localOnly: Bool, accounts: Set<String>) async throws -> SearchOutcome {
            SearchOutcome(messages: [], failures: localOnly ? [] : [failure])
        }
    }

    /// GRE-205 fix wave I3, re-review regression. `runSearch` used to write `searchFailures`
    /// unconditionally, including for `localOnly` searches -- whose `found.failures` is ALWAYS empty,
    /// since `LiveSearch.search`'s local branch never runs `AccountFanOut` -- and `searchAsYouType`
    /// calls it on every keystroke of two characters or more while a search is active. So: submit a
    /// search, account B's token fails, `syncFailures` correctly names it: type one more character,
    /// and the as-you-type call's empty report silently cleared it. `testASearchFailureIsMergedIntoSyncFailures`
    /// above submits one search and never follows it, which is why this slipped through review.
    func testALocalSearchDoesNotClearAFailureAHybridSearchReported() async throws {
        let c = await MailboxCoordinator(store: try await store(),
                                         search: SearchThatOnlyFailsOnHybridQueries(failure: oneFailure))
        await c.start()

        await c.submitSearch("hello")
        let afterHybrid = await c.syncFailures
        XCTAssertEqual(afterHybrid, [oneFailure], "sanity: the hybrid search must report it first")

        // The as-you-type call typing one more character makes: local FTS only, no fan-out, no
        // failures of its own -- and it must not be read as "account B is fine now".
        await c.searchAsYouType("hellos")

        let reported = await c.syncFailures
        XCTAssertEqual(reported, [oneFailure],
                       "a local search's empty report silently cleared a real hybrid search failure")
    }
}

/// `SyncFailureStatus.message(for:)` (GRE-205, task 11): the sentence the status line and, indirectly,
/// the Accounts pane both read. Pure, so the wording is tested without a view.
final class SyncFailureStatusTests: XCTestCase {
    func testNoFailuresIsSilent() {
        XCTAssertNil(SyncFailureStatus.message(for: []))
    }

    func testOneNamedAccountNamesIt() {
        let failure = AccountSyncFailure(accountId: "second", email: "b@example.com", message: "boom")
        XCTAssertEqual(SyncFailureStatus.message(for: [failure]), "Could not sync b@example.com.")
    }

    /// `accountLabel` already falls back to "an account" for a nil email; the sentence must read that
    /// fallback rather than a blank or a crash.
    func testOneAccountWithNoAddressFallsBackToAGenericLabel() {
        let failure = AccountSyncFailure(accountId: "second", email: nil, message: "boom")
        XCTAssertEqual(SyncFailureStatus.message(for: [failure]), "Could not sync an account.")
    }

    /// Offline is obvious and needs no address (founder, 2026-11-26: "we just say offline").
    func testOfflineSaysOnlyOffline() {
        let one = AccountSyncFailure(accountId: "a", email: "a@x.com", message: "boom", offline: true)
        let two = AccountSyncFailure(accountId: "b", email: "b@x.com", message: "boom", offline: true)
        XCTAssertEqual(SyncFailureStatus.message(for: [one]), "Offline.")
        XCTAssertEqual(SyncFailureStatus.message(for: [one, two]), "Offline.")
    }

    /// One account offline and another failing for a different reason is not "Offline".
    func testAMixOfOfflineAndAnotherFailureIsNotOffline() {
        let one = AccountSyncFailure(accountId: "a", email: "a@x.com", message: "boom", offline: true)
        let two = AccountSyncFailure(accountId: "b", email: "b@x.com", message: "boom")
        XCTAssertEqual(SyncFailureStatus.message(for: [one, two]), "Could not sync 2 accounts.")
    }

    /// An expired sign-in still outranks offline: it is the one the person can act on.
    func testAnExpiredSignInOutranksOffline() {
        let one = AccountSyncFailure(accountId: "a", email: "a@x.com", message: "boom", offline: true)
        let two = AccountSyncFailure(accountId: "b", email: "b@x.com", message: "boom", needsSignIn: true)
        XCTAssertEqual(SyncFailureStatus.message(for: [one, two]), "Sign in again to b@x.com.")
    }

    func testSeveralFailuresNameTheCount() {
        let failures = [
            AccountSyncFailure(accountId: "a", email: "a@x.com", message: "boom"),
            AccountSyncFailure(accountId: "b", email: "b@x.com", message: "boom"),
            AccountSyncFailure(accountId: "c", email: "c@x.com", message: "boom"),
        ]
        XCTAssertEqual(SyncFailureStatus.message(for: failures), "Could not sync 3 accounts.")
    }

    /// A nil `accountId` means the account LIST itself could not be read -- nothing synced, and there
    /// is no one account to blame. That is a different, truer sentence than naming "an account", which
    /// would send the user looking for one specific culprit when the real problem is broader.
    func testANilAccountIdReadsAsNothingSyncedRatherThanOneAccountFailing() {
        let enumerationFailure = AccountSyncFailure(accountId: nil, email: nil, message: "boom")
        let message = SyncFailureStatus.message(for: [enumerationFailure])
        XCTAssertNotNil(message)
        XCTAssertFalse(message!.contains("Could not sync an account"),
                       "an enumeration failure must not read like one named account failing")
    }
}

/// The coordinator's half of the scope (GRE-205).
@MainActor
final class MailboxScopeCoordinatorTests: XCTestCase {
    private func twoAccountStore() async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertAccount(Account(id: Account.migratedID, email: "personal@example.com", sortIndex: 0))
        try await s.upsertAccount(Account(id: "second", email: "work@example.com", sortIndex: 1))
        try await s.upsertLabels([Label(id: "INBOX", name: "Inbox", type: "system"),
                                  Label(id: "INBOX", name: "Inbox", type: "system", accountId: "second")])
        return s
    }

    func testItStartsScopedToEveryAccount() async throws {
        let c = MailboxCoordinator(store: try await twoAccountStore(), scopeDefaults: .transient())
        await c.start()
        XCTAssertEqual(c.scope, .all)
        XCTAssertEqual(c.scopedAccounts, [Account.migratedID, "second"])
    }

    func testChoosingOneAccountNarrowsTheResolvedSet() async throws {
        let c = MailboxCoordinator(store: try await twoAccountStore(), scopeDefaults: .transient())
        await c.start()
        await c.setScope(.account("second"))
        XCTAssertEqual(c.scopedAccounts, ["second"])
    }

    /// Persistence is the point: a scope that does not survive a relaunch is not a preference.
    func testTheScopeSurvivesANewCoordinatorOverTheSameDefaults() async throws {
        let store = try await twoAccountStore()
        let defaults = ScopeDefaults.transient()
        let first = MailboxCoordinator(store: store, scopeDefaults: defaults)
        await first.start()
        await first.setScope(.account("second"))

        let second = MailboxCoordinator(store: store, scopeDefaults: defaults)
        await second.start()

        XCTAssertEqual(second.scope, .account("second"))
    }

    func testAScopeWhoseAccountWasRemovedComesBackAsAll() async throws {
        let store = try await twoAccountStore()
        let defaults = ScopeDefaults.transient()
        let first = MailboxCoordinator(store: store, scopeDefaults: defaults)
        await first.start()
        await first.setScope(.account("second"))

        try await store.removeAccount(id: "second")
        let second = MailboxCoordinator(store: store, scopeDefaults: defaults)
        await second.start()

        XCTAssertEqual(second.scope, .all, "the app stayed scoped to a mailbox that no longer exists")
        XCTAssertEqual(second.scopedAccounts, [Account.migratedID])
    }

    /// Fix round 1, review finding 1: `setScope` updated `scopedAccounts` but never reloaded the
    /// sidebar, so changing scope left it listing the PREVIOUS scope's labels. On the migrated account
    /// this is invisible (its fixture matches the store's default), so each account here carries a
    /// DIFFERENT user label and the assertion is on the account that is NOT the default.
    func testChoosingAnAccountReloadsTheSidebarToThatAccountsLabels() async throws {
        let store = try MailStore()
        try await store.upsertAccount(Account(id: Account.migratedID, email: "personal@example.com", sortIndex: 0))
        try await store.upsertAccount(Account(id: "second", email: "work@example.com", sortIndex: 1))
        try await store.upsertLabels([
            Label(id: "INBOX", name: "Inbox", type: "system"),
            Label(id: "INBOX", name: "Inbox", type: "system", accountId: "second"),
            Label(id: "L-first", name: "Personal", type: "user"),
            Label(id: "L-second", name: "Work", type: "user", accountId: "second"),
        ])
        let c = MailboxCoordinator(store: store, scopeDefaults: .transient())
        await c.start()

        await c.setScope(.account("second"))

        let items = c.sidebar.sections.first { $0.id == "labels" }?.items ?? []
        let labelNames: [String] = items.compactMap { item in
            if case .userLabel(let label) = item { return label.name }
            return nil
        }
        XCTAssertEqual(labelNames, ["Work"],
                       "the sidebar must show the SCOPED account's labels, not the one it started on")
    }

    /// The label-collision review's own out-of-scope observation, closed here: `loadSidebar`'s
    /// re-point search only ever finds a label still in the new scope, and had no `else` for one that
    /// fell out of it. Narrowing the scope away from a selected label's account left the selection
    /// stuck on a sidebar row that no longer existed -- no highlighted row, and `reloadList` left
    /// querying a label the new scope can never match.
    func testNarrowingTheScopeAwayFromASelectedLabelsAccountFallsBackToInbox() async throws {
        let store = try MailStore()
        try await store.upsertAccount(Account(id: Account.migratedID, email: "personal@example.com", sortIndex: 0))
        try await store.upsertAccount(Account(id: "second", email: "work@example.com", sortIndex: 1))
        try await store.upsertLabels([
            Label(id: "INBOX", name: "Inbox", type: "system"),
            Label(id: "INBOX", name: "Inbox", type: "system", accountId: "second"),
            Label(id: "L-first", name: "Personal", type: "user"),
            Label(id: "L-second", name: "Work", type: "user", accountId: "second"),
        ])
        try await store.upsertThreads([Thread(id: "tA")])
        try await store.upsertMessages([Message(id: "mA", threadId: "tA", sender: "a@x.com", subject: "S",
                                                snippet: "hi", internalDate: Date(timeIntervalSince1970: 1))])
        try await store.upsertMessageLabels([MessageLabel(messageId: "mA", labelId: "INBOX")])

        let c = MailboxCoordinator(store: store, scopeDefaults: .transient())
        await c.start()
        await c.select(item: .userLabel(UserLabel(account: "second", labelID: "L-second", name: "Work")))
        guard case .userLabel = c.selection else {
            return XCTFail("sanity: selecting the label did not stick")
        }

        await c.setScope(.account(Account.migratedID))

        let inbox = SidebarItem.systemLabel(id: "INBOX", name: "Inbox")
        XCTAssertEqual(c.selection, inbox,
                       "a selected label whose account left the scope must fall back to the Inbox")
        XCTAssertTrue(c.sidebar.sections.flatMap(\.items).contains(inbox),
                      "the fallback selection must be a row the sidebar actually shows")
        XCTAssertEqual(c.list.rows.map(\.id), [.thread("tA")],
                       "the list must show the fallback mailbox, not stay queried for the abandoned label")
    }

    /// The mirror of the test above, through the OTHER trigger the ruling names: the label's account is
    /// removed altogether, via the exact production entry point `FarnsworthApp.onAccountsChanged` calls
    /// (`reloadAccounts`), not a bare store write plus an unrelated method.
    func testRemovingTheSelectedLabelsAccountFallsBackToInbox() async throws {
        let store = try MailStore()
        try await store.upsertAccount(Account(id: Account.migratedID, email: "personal@example.com", sortIndex: 0))
        try await store.upsertAccount(Account(id: "second", email: "work@example.com", sortIndex: 1))
        try await store.upsertLabels([
            Label(id: "INBOX", name: "Inbox", type: "system"),
            Label(id: "INBOX", name: "Inbox", type: "system", accountId: "second"),
            Label(id: "L-first", name: "Personal", type: "user"),
            Label(id: "L-second", name: "Work", type: "user", accountId: "second"),
        ])
        try await store.upsertThreads([Thread(id: "tA")])
        try await store.upsertMessages([Message(id: "mA", threadId: "tA", sender: "a@x.com", subject: "S",
                                                snippet: "hi", internalDate: Date(timeIntervalSince1970: 1))])
        try await store.upsertMessageLabels([MessageLabel(messageId: "mA", labelId: "INBOX")])

        let c = MailboxCoordinator(store: store, scopeDefaults: .transient())
        await c.start()
        await c.select(item: .userLabel(UserLabel(account: "second", labelID: "L-second", name: "Work")))
        guard case .userLabel = c.selection else {
            return XCTFail("sanity: selecting the label did not stick")
        }

        try await store.removeAccount(id: "second")
        // The exact entry point `FarnsworthApp` calls from `SettingsView.onAccountsChanged`.
        await c.reloadAccounts()

        let inbox = SidebarItem.systemLabel(id: "INBOX", name: "Inbox")
        XCTAssertEqual(c.selection, inbox,
                       "a selected label whose account was removed must fall back to the Inbox")

        // Matches `testRemovingTheScopedAccountFallsBackToAllAndTheListRecovers`: `reloadAccounts`
        // corrects `selection`/`scopedAccounts` but does not itself reload the list, so its caller
        // does, exactly once.
        await c.refresh()
        XCTAssertTrue(c.sidebar.sections.flatMap(\.items).contains(inbox),
                      "the fallback selection must be a row the sidebar actually shows")
        XCTAssertEqual(c.list.rows.map(\.id), [.thread("tA")],
                       "the list must show the fallback mailbox, not stay queried for the removed account's label")
    }

    /// Negative case: narrowing the scope TO the account a selected label already belongs to must not
    /// fall back to the Inbox -- its account never left scope, so the existing re-point-by-identity
    /// behaviour (see `loadSidebar`) is all that applies.
    func testNarrowingTheScopeToASelectedLabelsOwnAccountKeepsIt() async throws {
        let store = try MailStore()
        try await store.upsertAccount(Account(id: Account.migratedID, email: "personal@example.com", sortIndex: 0))
        try await store.upsertAccount(Account(id: "second", email: "work@example.com", sortIndex: 1))
        try await store.upsertLabels([
            Label(id: "INBOX", name: "Inbox", type: "system"),
            Label(id: "INBOX", name: "Inbox", type: "system", accountId: "second"),
            Label(id: "L-first", name: "Personal", type: "user"),
            Label(id: "L-second", name: "Work", type: "user", accountId: "second"),
        ])
        let c = MailboxCoordinator(store: store, scopeDefaults: .transient())
        await c.start()
        await c.select(item: .userLabel(UserLabel(account: Account.migratedID, labelID: "L-first", name: "Personal")))

        await c.setScope(.account(Account.migratedID))

        guard case .userLabel(let selected) = c.selection else {
            return XCTFail("a label whose account is still in scope must not fall back to the Inbox")
        }
        XCTAssertEqual(selected.account, Account.migratedID)
        XCTAssertEqual(selected.labelID, "L-first")
    }

    /// The stale-row case the two tests above do not cover: `select(item:)` itself must apply the SAME
    /// fallback rule, not just `reloadAccounts`/`loadSidebar`. The sidebar redraws only on its own
    /// reload, so a `.userLabel` row whose account just left the scope is still a visible, clickable
    /// row until that happens -- clicking it must not undo a fallback that already ran, or select a
    /// label the current scope can never match in the first place.
    func testClickingAStaleLabelRowWhoseAccountHasLeftScopeFallsBackToInbox() async throws {
        let store = try MailStore()
        try await store.upsertAccount(Account(id: Account.migratedID, email: "personal@example.com", sortIndex: 0))
        try await store.upsertAccount(Account(id: "second", email: "work@example.com", sortIndex: 1))
        try await store.upsertLabels([
            Label(id: "INBOX", name: "Inbox", type: "system"),
            Label(id: "INBOX", name: "Inbox", type: "system", accountId: "second"),
            Label(id: "L-second", name: "Work", type: "user", accountId: "second"),
        ])
        try await store.upsertThreads([Thread(id: "tA")])
        try await store.upsertMessages([Message(id: "mA", threadId: "tA", sender: "a@x.com", subject: "S",
                                                snippet: "hi", internalDate: Date(timeIntervalSince1970: 1))])
        try await store.upsertMessageLabels([MessageLabel(messageId: "mA", labelId: "INBOX")])

        let c = MailboxCoordinator(store: store, scopeDefaults: .transient())
        await c.start()
        // The selection is the Inbox, not the label, when the account leaves scope -- so
        // `reloadAccounts`'s own fallback (already covered above) has nothing to correct here.
        await c.setScope(.account(Account.migratedID))
        XCTAssertEqual(c.scopedAccounts, [Account.migratedID])

        // The stale row: the sidebar has not reloaded since the narrowing, so this is exactly the item
        // a real click on the still-visible row would still send.
        let stale = SidebarItem.userLabel(UserLabel(account: "second", labelID: "L-second", name: "Work"))
        await c.select(item: stale)

        let inbox = SidebarItem.systemLabel(id: "INBOX", name: "Inbox")
        XCTAssertEqual(c.selection, inbox,
                       "selecting a stale row for an out-of-scope account must fall back to the Inbox")
        XCTAssertEqual(c.list.rows.map(\.id), [.thread("tA")],
                       "the list must show the fallback mailbox, not the label the click asked for")
    }

    /// A coordinator with a conversation already open in the named account, for the two tests below.
    ///
    /// It uses the account the caller names, never the migrated one by default: a fixture that opens
    /// `Account.migratedID`'s own conversation cannot distinguish "kept its place" from "the scope check
    /// never ran", because that account is `MailboxScope.accountIDs`'s own fallback default. This is the
    /// same trap step three's review found in `reconcileLabels` (GRE-205 morning slice, finding 1).
    private func coordinatorWithOpenConversation(inAccount accountID: String) async throws -> (MailboxCoordinator, MailStore) {
        let store = try await twoAccountStore()
        let threadID = "t-\(accountID)"
        try await store.upsertThreads([Thread(id: threadID, accountId: accountID)])
        try await store.upsertMessages([Message(id: "m-\(accountID)", threadId: threadID, sender: "a@x.com",
                                                subject: "S", snippet: "hi",
                                                internalDate: Date(timeIntervalSince1970: 1),
                                                accountId: accountID)])
        let c = MailboxCoordinator(store: store, scopeDefaults: .transient())
        await c.start()
        // The real account, not the `.thread(threadID)` helper's migrated-account default (Task 6):
        // `reading.accountID` now comes straight from the target rather than being re-derived from the
        // loaded row, so a target naming the wrong account finds nothing and leaves it nil, which is
        // indistinguishable from "nothing open" to the scope check below.
        await c.select(.thread(account: accountID, id: threadID))
        return (c, store)
    }

    /// Keeping the user's place, the way `setListMode` does. Narrowing to the account you are already
    /// reading must not throw the conversation away.
    ///
    /// The brief that specified this test named the field `reading.threadID`; `ReadingPaneModel` has
    /// carried `target: MailTarget?` instead of a bare `threadID` since GRE-448 generalised it to cover
    /// non-threaded mode, so the assertion below reads `target` rather than a property that no longer
    /// exists (repo convention: fix a brief's stale interface rather than reintroduce it).
    func testNarrowingTheScopeKeepsAConversationThatIsStillInIt() async throws {
        let (c, store) = try await coordinatorWithOpenConversation(inAccount: "second")
        _ = store
        await c.setScope(.account("second"))
        XCTAssertNotNil(c.reading.target)
    }

    func testNarrowingTheScopeClearsAConversationThatFellOutOfIt() async throws {
        let (c, store) = try await coordinatorWithOpenConversation(inAccount: "second")
        _ = store
        await c.setScope(.account(Account.migratedID))
        XCTAssertNil(c.reading.target, "the pane kept showing mail from an account no longer in scope")
    }

    /// GRE-205 fix wave I2. Widening the scope while a search is showing results must not leave the
    /// PREVIOUS scope's hits under a heading that now promises every account: `reloadList()`'s
    /// `isSearching` branch only re-filters `searchResultMessageIDs` -- ids matched against the OLD
    /// scope -- which can only ever SHRINK them, never surface a hit the old scope excluded.
    func testWideningTheScopeReRunsAnInProgressSearch() async throws {
        let search = SearchTests.FakeSearch()
        let c = MailboxCoordinator(store: try await twoAccountStore(), search: search, scopeDefaults: .transient())
        await c.start()
        await c.setScope(.account(Account.migratedID))
        await search.setResult(["m1"])
        // Mirrors `SearchAffordanceTests.testPickingAMailboxClearsTheSearchField`'s order: the Enter
        // search first (deterministic, fully awaited), then the field text -- which also schedules
        // its own as-you-type search and is left to interleave freely, because `scopedAccounts` is
        // already updated by the time `setScope` returns below, so whichever search lands last reads
        // the SAME new scope either way.
        await c.submitSearch("hello")
        c.updateSearchQuery("hello")
        XCTAssertTrue(c.isSearching, "sanity: the search must actually be showing before the scope changes")

        await c.setScope(.all)

        let calls = await search.calls
        XCTAssertEqual(calls.last?.query, "hello", "the scope change must re-run the SAME query")
        XCTAssertEqual(calls.last?.accounts, [Account.migratedID, "second"],
                       "the re-run must use the NEW scope, not the one the search first ran under")
    }

    /// GRE-205 task 9's own headline deliverable: `FarnsworthApp` wires `SettingsView.onAccountsChanged`
    /// to exactly this call. Without it, removing the account a scope names leaves `scopedAccounts`
    /// holding a deleted id -- `MailboxScope.resolve` already falls back to `.all`, but nothing runs it
    /// until the next relaunch, so every query matches nothing and the mailbox goes silently empty.
    func testRemovingTheScopedAccountFallsBackToAllAndTheListRecovers() async throws {
        let store = try await twoAccountStore()
        try await store.upsertThreads([Thread(id: "t1")])
        try await store.upsertMessages([Message(id: "m1", threadId: "t1", sender: "a@x.com",
                                                subject: "S", snippet: "hi",
                                                internalDate: Date(timeIntervalSince1970: 1))])
        try await store.upsertMessageLabels([MessageLabel(messageId: "m1", labelId: "INBOX")])

        let c = MailboxCoordinator(store: store, scopeDefaults: .transient())
        await c.start()
        await c.setScope(.account("second"))
        XCTAssertTrue(c.list.rows.isEmpty, "sanity: 'second' has no mail of its own")

        try await store.removeAccount(id: "second")
        // The exact entry point `FarnsworthApp` calls from `SettingsView.onAccountsChanged`.
        await c.reloadAccounts()
        XCTAssertEqual(c.scope, .all, "a scope naming a deleted account must fall back to All Accounts")

        await c.refresh()
        XCTAssertFalse(c.list.rows.isEmpty,
                       "the mailbox stayed silently empty after its scoped account was removed")
    }

    /// The mirror of the test above, and the founder's actual 2026-09-25 decision: adding an account
    /// asks nothing and moves nothing, because the scope picker is already right there. This is what
    /// replaced the deleted "together or separately?" question (A1) -- the question's own tests could
    /// not survive its removal, so this pins the OBSERVABLE guarantee the founder chose instead, at the
    /// layer that actually owns it. `reloadAccounts()` is the exact entry point
    /// `AccountsSettingsModel.onAccountsChanged` triggers after a successful add (see `FarnsworthApp`'s
    /// `SettingsSceneContent.onAccountsChanged`), so it is what this drives, not a bare store write.
    func testAddingAnAccountLeavesANarrowedScopeUnchanged() async throws {
        let store = try MailStore()
        try await store.upsertAccount(Account(id: Account.migratedID, email: "personal@example.com", sortIndex: 0))
        try await store.upsertLabels([Label(id: "INBOX", name: "Inbox", type: "system")])
        let c = MailboxCoordinator(store: store, scopeDefaults: .transient())
        await c.start()
        await c.setScope(.account(Account.migratedID))

        try await store.upsertAccount(Account(id: "second", email: "work@example.com", sortIndex: 1))
        await c.reloadAccounts()

        XCTAssertEqual(c.scope, .account(Account.migratedID),
                       "adding a second account must not move a mailbox already scoped to one account")
        XCTAssertEqual(c.scopedAccounts, [Account.migratedID])
    }

    /// The `.all` half of the same guarantee: a second account's mail simply APPEARS in the unified
    /// view, with no dialog and no scope change of any kind.
    func testAddingAnAccountJoinsAnUnnarrowedScope() async throws {
        let store = try MailStore()
        try await store.upsertAccount(Account(id: Account.migratedID, email: "personal@example.com", sortIndex: 0))
        try await store.upsertLabels([Label(id: "INBOX", name: "Inbox", type: "system")])
        let c = MailboxCoordinator(store: store, scopeDefaults: .transient())
        await c.start()
        XCTAssertEqual(c.scope, .all, "sanity: a single account starts unscoped")

        try await store.upsertAccount(Account(id: "second", email: "work@example.com", sortIndex: 1))
        await c.reloadAccounts()

        XCTAssertEqual(c.scope, .all)
        XCTAssertEqual(c.scopedAccounts, [Account.migratedID, "second"],
                       "the new account's mail must appear in the unified view with no question asked")
    }
}
