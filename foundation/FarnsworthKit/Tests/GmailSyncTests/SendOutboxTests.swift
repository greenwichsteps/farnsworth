import XCTest
@testable import GmailSync
@testable import MailStore
import GmailAPI

final class SendOutboxTests: XCTestCase {
    private func make() async throws -> (SendOutbox, FakeGmailAPI, MailStore) {
        let api = FakeGmailAPI(); api.nextDraftRef = DraftRef(draftId: "draft-1", messageId: nil, threadId: nil)
        let store = try MailStore()
        return (SendOutbox(api: api, store: store), api, store)
    }

    func testEnqueueContentCreatesDraftAndQueuedRow() async throws {
        let (ob, api, store) = try await make()
        _ = try await ob.enqueueContent(to: ["a@b.com"], cc: [], bcc: [], subject: "Hi", text: "hey", html: nil,
                                        attachments: [], inReplyTo: nil, references: [], threadId: nil, toSummary: "a@b.com")
        XCTAssertEqual(api.createdDrafts.count, 1)
        let e = try await store.outboxEntries().first
        XCTAssertEqual(e?.draftId, "draft-1"); XCTAssertEqual(e?.status, "queued")
    }
    func testFlushSendsDraftAndDeletesRow() async throws {
        let (ob, api, store) = try await make()
        _ = try await ob.enqueueContent(to: ["a@b.com"], cc: [], bcc: [], subject: "Hi", text: "hey", html: nil,
                                        attachments: [], inReplyTo: nil, references: [], threadId: nil, toSummary: "a@b.com")
        await ob.flush()
        XCTAssertEqual(api.sentDraftIDs, ["draft-1"])
        let count1 = try await store.outboxCount(accounts: [Account.migratedID])
        XCTAssertEqual(count1, 0)          // sent -> row removed
    }
    func testFlushOnConsumedDraft404IsIdempotentSuccess() async throws {
        let (ob, api, store) = try await make()
        _ = try await ob.enqueueContent(to: ["a@b.com"], cc: [], bcc: [], subject: "Hi", text: nil, html: nil,
                                        attachments: [], inReplyTo: nil, references: [], threadId: nil, toSummary: "a@b.com")
        api.sendDraftBehavior["draft-1"] = .http(status: 404, body: "not found")   // already sent
        await ob.flush()
        let count2 = try await store.outboxCount(accounts: [Account.migratedID])
        XCTAssertEqual(count2, 0)          // 404 treated as success, row removed
    }
    func testTransientErrorMarksFailedAndKeepsRow() async throws {
        let (ob, api, store) = try await make()
        _ = try await ob.enqueueContent(to: ["a@b.com"], cc: [], bcc: [], subject: "Hi", text: nil, html: nil,
                                        attachments: [], inReplyTo: nil, references: [], threadId: nil, toSummary: "a@b.com")
        api.sendDraftBehavior["draft-1"] = .http(status: 503, body: "unavailable")
        await ob.flush()
        let e = try await store.outboxEntries().first
        XCTAssertEqual(e?.status, "failed"); XCTAssertEqual(e?.attempts, 1); XCTAssertNotNil(e?.lastError)
        api.sendDraftBehavior["draft-1"] = nil                    // recovered
        await ob.retry(id: e!.id)
        let count3 = try await store.outboxCount(accounts: [Account.migratedID])
        XCTAssertEqual(count3, 0)          // retry sends it
    }
    func testEnqueueExistingDraftRowsWithoutNewCreate() async throws {
        let (ob, api, store) = try await make()
        _ = try await ob.enqueueExistingDraft(draftId: "draft-7", threadId: "T", toSummary: "a@b.com", subject: "Hi")
        XCTAssertEqual(api.createdDrafts.count, 0)
        let first = try await store.outboxEntries().first
        XCTAssertEqual(first?.draftId, "draft-7")
        await ob.flush()
        let count4 = try await store.outboxCount(accounts: [Account.migratedID])
        XCTAssertEqual(api.sentDraftIDs, ["draft-7"]); XCTAssertEqual(count4, 0)
    }
    func testFlushSkipsRowAlreadyClaimed() async throws {
        let (ob, api, store) = try await make()
        let id = try await ob.enqueueContent(to: ["a@b.com"], cc: [], bcc: [], subject: "Hi", text: "hey", html: nil,
                                             attachments: [], inReplyTo: nil, references: [], threadId: nil, toSummary: "a@b.com")
        try await store.setOutboxStatus(id: id, status: "sending", attempts: 0, lastError: nil)   // another flush owns it
        await ob.flush()
        XCTAssertTrue(api.sentDraftIDs.isEmpty)   // skipped, not re-sent
    }
    func testEnqueueContentOfflineInsertsNoRow() async throws {
        let (ob, api, store) = try await make()
        api.createDraftError = .http(status: 503, body: "offline")
        do {
            _ = try await ob.enqueueContent(to: ["a@b.com"], cc: [], bcc: [], subject: "Hi", text: "hey", html: nil,
                                            attachments: [], inReplyTo: nil, references: [], threadId: nil, toSummary: "a@b.com")
            XCTFail("expected throw")
        } catch { /* expected */ }
        let count = try await store.outboxCount(accounts: [Account.migratedID])
        XCTAssertEqual(count, 0)
    }
    func testCancelDeletesDraftAndRow() async throws {
        let (ob, api, store) = try await make()
        let id = try await ob.enqueueContent(to: ["a@b.com"], cc: [], bcc: [], subject: "Hi", text: nil, html: nil,
                                             attachments: [], inReplyTo: nil, references: [], threadId: nil, toSummary: "a@b.com")
        await ob.cancel(id: id)
        XCTAssertEqual(api.deletedDraftIDs, ["draft-1"])
        let count5 = try await store.outboxCount(accounts: [Account.migratedID])
        XCTAssertEqual(count5, 0)
    }

    /// Review 3-compose-send #8: Cancel on a row a flush is already sending must not delete the
    /// draft out from under it (the message might go out and the row vanish as if canceled, or be
    /// deleted mid-send). The row stays; nothing is deleted.
    func testCancelLeavesARowThatIsBeingSent() async throws {
        let (ob, api, store) = try await make()
        let id = try await ob.enqueueContent(to: ["a@b.com"], cc: [], bcc: [], subject: "Hi", text: nil, html: nil,
                                             attachments: [], inReplyTo: nil, references: [], threadId: nil, toSummary: "a@b.com")
        let claimed = try await store.claimOutboxForSending(id: id)
        XCTAssertTrue(claimed)
        await ob.cancel(id: id)
        XCTAssertEqual(api.deletedDraftIDs, [], "a draft on its way out was deleted")
        let left = try await store.outboxCount(accounts: [Account.migratedID])
        XCTAssertEqual(left, 1)
    }

    // GRE-297 follow-up (attempt cap): a permanently-failing send must NOT auto-retry forever.
    // Before this, `flush` re-sent every 'failed' row on every tick, churning attempts without bound.
    func testAutoRetryStopsAtCap() async throws {
        let (ob, api, store) = try await make()
        let id = try await ob.enqueueContent(to: ["a@b.com"], cc: [], bcc: [], subject: "Hi", text: nil, html: nil,
                                             attachments: [], inReplyTo: nil, references: [], threadId: nil, toSummary: "a@b.com")
        api.sendDraftBehavior["draft-1"] = .http(status: 400, body: "bad recipient")   // permanent failure
        var t = Date(timeIntervalSince1970: 1000)
        for _ in 0..<(SendOutbox.maxAutoAttempts + 5) {
            await ob.flush(now: t)
            t = t.addingTimeInterval(100_000)   // always well past any backoff window
        }
        let e = try await store.outboxEntries().first(where: { $0.id == id })
        XCTAssertEqual(e?.status, "failed")
        XCTAssertEqual(e?.attempts, SendOutbox.maxAutoAttempts, "auto-retry must stop at the cap")
        XCTAssertEqual(api.sendDraftCalls.count, SendOutbox.maxAutoAttempts, "no sendDraft past the cap")
    }

    /// Review 3-compose-send #4: a network outage of a few minutes is not a refusal. Sends that fail
    /// because the network or Gmail is down keep being retried (still with backoff), so the message goes
    /// out once the network is back, without the user finding it in the Outbox and pressing Retry.
    func testAnOutageDoesNotUseUpTheAutoRetries() async throws {
        let (ob, api, store) = try await make()
        let id = try await ob.enqueueContent(to: ["a@b.com"], cc: [], bcc: [], subject: "Hi", text: nil, html: nil,
                                             attachments: [], inReplyTo: nil, references: [], threadId: nil, toSummary: "a@b.com")
        api.sendDraftTransportError["draft-1"] = URLError(.notConnectedToInternet)
        var t = Date(timeIntervalSince1970: 1000)
        for _ in 0..<(SendOutbox.maxAutoAttempts + 5) { await ob.flush(now: t); t = t.addingTimeInterval(100_000) }
        api.sendDraftTransportError["draft-1"] = nil
        api.sendDraftBehavior["draft-1"] = .http(status: 503, body: "unavailable")
        for _ in 0..<(SendOutbox.maxAutoAttempts + 5) { await ob.flush(now: t); t = t.addingTimeInterval(100_000) }
        let e = try await store.outboxEntries().first(where: { $0.id == id })
        XCTAssertLessThan(e?.attempts ?? 0, SendOutbox.maxAutoAttempts, "an outage used up the auto-retries")
        api.sendDraftBehavior["draft-1"] = nil                     // the network is back
        await ob.flush(now: t)
        XCTAssertEqual(api.sentDraftIDs, ["draft-1"], "the send did not go out once the network was back")
        let left = try await store.outboxCount(accounts: [Account.migratedID])
        XCTAssertEqual(left, 0)
    }

    // Backoff: a just-failed row is not retried again until its backoff window elapses.
    func testBackoffDefersAutoRetry() async throws {
        let (ob, api, store) = try await make()
        let id = try await ob.enqueueContent(to: ["a@b.com"], cc: [], bcc: [], subject: "Hi", text: nil, html: nil,
                                             attachments: [], inReplyTo: nil, references: [], threadId: nil, toSummary: "a@b.com")
        api.sendDraftBehavior["draft-1"] = .http(status: 503, body: "unavailable")
        let t0 = Date(timeIntervalSince1970: 1000)
        await ob.flush(now: t0)                                    // attempt 1 fails
        XCTAssertEqual(api.sendDraftCalls.count, 1)
        await ob.flush(now: t0.addingTimeInterval(0.25))           // within backoff -> skip
        XCTAssertEqual(api.sendDraftCalls.count, 1, "within backoff -> not retried")
        let e1 = try await store.outboxEntries().first(where: { $0.id == id })
        XCTAssertEqual(e1?.attempts, 1)
        await ob.flush(now: t0.addingTimeInterval(SendOutbox.retryDelay(afterAttempts: 1) + 1))   // past backoff -> retry
        XCTAssertEqual(api.sendDraftCalls.count, 2, "past backoff -> retried")
    }

    // Manual Retry forces one attempt regardless of the cap (the user explicitly asked).
    func testManualRetryBypassesCap() async throws {
        let (ob, api, store) = try await make()
        let id = try await ob.enqueueContent(to: ["a@b.com"], cc: [], bcc: [], subject: "Hi", text: nil, html: nil,
                                             attachments: [], inReplyTo: nil, references: [], threadId: nil, toSummary: "a@b.com")
        api.sendDraftBehavior["draft-1"] = .http(status: 400, body: "bad")   // permanent
        var t = Date(timeIntervalSince1970: 1000)
        for _ in 0..<(SendOutbox.maxAutoAttempts + 3) { await ob.flush(now: t); t = t.addingTimeInterval(100_000) }
        let cappedAttempts = try await store.outboxEntries().first(where: { $0.id == id })?.attempts
        XCTAssertEqual(cappedAttempts, SendOutbox.maxAutoAttempts)
        let sentBefore = api.sentDraftIDs.count
        api.sendDraftBehavior["draft-1"] = nil                     // recovered
        await ob.retry(id: id)                                     // user forces it
        XCTAssertEqual(api.sentDraftIDs.count, sentBefore + 1, "manual retry forces one attempt past the cap")
        let finalCount = try await store.outboxCount(accounts: [Account.migratedID])
        XCTAssertEqual(finalCount, 0, "the forced retry succeeded -> row removed")
    }
}

/// Undo Send (GRE-200): a hold on the row, and a way to take it back before the hold expires.
final class UndoSendTests: XCTestCase {
    private func make() async throws -> (SendOutbox, FakeGmailAPI, MailStore) {
        let api = FakeGmailAPI(); api.nextDraftRef = DraftRef(draftId: "draft-1", messageId: nil, threadId: nil)
        let store = try MailStore()
        return (SendOutbox(api: api, store: store), api, store)
    }

    private func enqueue(_ ob: SendOutbox, holdUntil: Date?) async throws -> String {
        try await ob.enqueueContent(to: ["a@b.com"], cc: [], bcc: [], subject: "Hi", text: "hey", html: nil,
                                    attachments: [], inReplyTo: nil, references: [], threadId: nil,
                                    toSummary: "a@b.com", sendAfter: holdUntil)
    }

    private let t0 = Date(timeIntervalSince1970: 1_000)

    func testAHeldRowIsNotSentUntilItsHoldExpires() async throws {
        let (ob, api, store) = try await make()
        _ = try await enqueue(ob, holdUntil: t0.addingTimeInterval(10))

        await ob.flush(now: t0.addingTimeInterval(9))
        XCTAssertTrue(api.sentDraftIDs.isEmpty, "the message went out during its undo window")
        let stillQueued = try await store.outboxEntries().first?.status
        XCTAssertEqual(stillQueued, "queued", "a hold is not a status; the row must stay queued")

        await ob.flush(now: t0.addingTimeInterval(10))
        XCTAssertEqual(api.sentDraftIDs, ["draft-1"])
    }

    /// The default. Nothing that does not ask for a hold may acquire one, or every send in the app
    /// silently gains a delay.
    func testAnUnheldRowSendsOnTheFirstFlush() async throws {
        let (ob, api, _) = try await make()
        _ = try await enqueue(ob, holdUntil: nil)
        await ob.flush(now: t0)
        XCTAssertEqual(api.sentDraftIDs, ["draft-1"])
    }

    /// Undo means "not yet", not "throw it away". `cancel` is the destructive one.
    func testUndoRemovesTheRowAndKeepsTheGmailDraft() async throws {
        let (ob, api, store) = try await make()
        let id = try await enqueue(ob, holdUntil: t0.addingTimeInterval(10))

        let undone = await ob.undo(id: id)
        XCTAssertTrue(undone)
        let count = try await store.outboxCount(accounts: [Account.migratedID])
        XCTAssertEqual(count, 0)
        XCTAssertTrue(api.deletedDraftIDs.isEmpty, "undo destroyed the message instead of leaving it in Drafts")

        await ob.flush(now: t0.addingTimeInterval(60))
        XCTAssertTrue(api.sentDraftIDs.isEmpty, "an undone message sent itself on a later flush")
    }

    /// Undo races the flush by construction: the user presses it as the hold expires. Once a flush
    /// owns the row the answer must be no, and the caller has to report that rather than claim an
    /// undo that did not happen.
    func testUndoRefusesOnceTheSendIsClaimed() async throws {
        let (ob, _, store) = try await make()
        let id = try await enqueue(ob, holdUntil: t0.addingTimeInterval(10))
        let claimed = try await store.claimOutboxForSending(id: id)
        XCTAssertTrue(claimed)

        let undone = await ob.undo(id: id)
        XCTAssertFalse(undone, "undo reported success for a send already on the wire")
        let count = try await store.outboxCount(accounts: [Account.migratedID])
        XCTAssertEqual(count, 1, "the in-flight row was deleted out from under the flush")
    }

    func testUndoOfSomethingAlreadyGoneIsNotAnUndo() async throws {
        let (ob, _, _) = try await make()
        let undone = await ob.undo(id: "never-existed")
        XCTAssertFalse(undone)
    }
}

/// What the whole-branch review found about holds (2026-09-23).
final class HeldRowLifecycleTests: XCTestCase {
    private func make() async throws -> (SendOutbox, FakeGmailAPI, MailStore) {
        let api = FakeGmailAPI(); api.nextDraftRef = DraftRef(draftId: "draft-1", messageId: nil, threadId: nil)
        let store = try MailStore()
        return (SendOutbox(api: api, store: store), api, store)
    }

    private let t0 = Date(timeIntervalSince1970: 1_000)

    private func held(_ ob: SendOutbox) async throws -> String {
        try await ob.enqueueContent(to: ["a@b.com"], cc: [], bcc: [], subject: "Hi", text: "hey", html: nil,
                                    attachments: [], inReplyTo: nil, references: [], threadId: nil,
                                    toSummary: "a@b.com", sendAfter: t0.addingTimeInterval(3_600))
    }

    /// The Critical. The hold is client-side, so the wake-up task that sends a held row dies with the
    /// process: pressing Send and then quitting inside the window left the message unsent, in Drafts,
    /// with nothing saying so, until the next launch. Quitting means "done waiting".
    func testAQuitSendsWhatIsStillHeld() async throws {
        let (ob, api, store) = try await make()
        _ = try await held(ob)

        await ob.flush(now: t0)
        XCTAssertTrue(api.sentDraftIDs.isEmpty, "the ordinary flush must still honour the hold")

        await ob.flush(now: t0, ignoringHolds: true)
        XCTAssertEqual(api.sentDraftIDs, ["draft-1"])
        let left = try await store.outboxCount(accounts: [Account.migratedID])
        XCTAssertEqual(left, 0)
    }

    /// Retry is an explicit "send it now", so it clears the hold as well as the cap and the backoff.
    /// Leaving the hold made Retry on a held row do nothing and say nothing.
    func testRetryClearsTheHold() async throws {
        let (ob, api, _) = try await make()
        let id = try await held(ob)

        await ob.retry(id: id)

        XCTAssertEqual(api.sentDraftIDs, ["draft-1"])
    }

    /// A row inside its undo window is a send in progress, not a send in trouble. Counting it put an
    /// `Outbox (1)` row in the sidebar for the length of every single send, one row from a Cancel that
    /// DELETES the message.
    func testAHeldRowIsNotCountedAsOutboxBusiness() async throws {
        let (ob, _, store) = try await make()
        _ = try await held(ob)

        let whileHeld = try await store.outboxCount(accounts: [Account.migratedID], now: t0)
        XCTAssertEqual(whileHeld, 0)

        let afterwards = try await store.outboxCount(accounts: [Account.migratedID], now: t0.addingTimeInterval(7_200))
        XCTAssertEqual(afterwards, 1, "a row past its hold is ordinary outbox business again")

        let all = try await store.outboxEntries().count
        XCTAssertEqual(all, 1, "the row itself must still be there")
    }
}
