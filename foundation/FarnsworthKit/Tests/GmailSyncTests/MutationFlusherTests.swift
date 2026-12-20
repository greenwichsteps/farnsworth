import XCTest
import GmailAPI
import MailStore
@testable import GmailSync

final class MutationFlusherTests: XCTestCase {
    private func store() async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertLabels([Label(id: "INBOX", name: "Inbox", type: "system"),
                                  Label(id: "STARRED", name: "Starred", type: "system")])
        try await s.upsertThreads([Thread(id: "T1")])
        try await s.upsertMessages([Message(id: "M1", threadId: "T1"), Message(id: "M2", threadId: "T1"),
                                    Message(id: "M3", threadId: "T1")])
        try await s.upsertMessageLabels([MessageLabel(messageId: "M1", labelId: "INBOX"),
                                         MessageLabel(messageId: "M2", labelId: "INBOX"),
                                         MessageLabel(messageId: "M3", labelId: "INBOX")])
        return s
    }

    func testSuccessDequeues() async throws {
        let s = try await store()
        try await s.setStarred(messageID: "M1", true)
        let api = FakeGmailAPI()
        try await MutationFlusher(api: api, store: s).flush()
        XCTAssertEqual(api.modifiedIDs, ["M1"])
        let pending = try await s.pendingMutations()
        XCTAssertTrue(pending.isEmpty)
    }

    func testRetryableRetainsAndBumps() async throws {
        let s = try await store()
        try await s.setStarred(messageID: "M2", true)
        let api = FakeGmailAPI()
        api.modifyBehavior["M2"] = .http(status: 503, body: "")
        try await MutationFlusher(api: api, store: s).flush()
        let q = try await s.pendingMutations()
        XCTAssertEqual(q.map(\.messageId), ["M2"])
        XCTAssertEqual(q.first?.attempts, 1)
    }

    func testRetryableBacksOffThenRetries() async throws {
        let s = try await store()
        try await s.setStarred(messageID: "M2", true)
        let api = FakeGmailAPI()
        api.modifyBehavior["M2"] = .http(status: 503, body: "")   // persistently retryable
        let t0 = Date(timeIntervalSince1970: 1000)
        let flusher = MutationFlusher(api: api, store: s)

        try await flusher.flush(now: t0)                          // attempt 1 fails
        var q = try await s.pendingMutations()
        XCTAssertEqual(q.first?.attempts, 1)

        try await flusher.flush(now: t0.addingTimeInterval(1))    // within the 2^1=2s backoff -> skipped
        q = try await s.pendingMutations()
        XCTAssertEqual(q.first?.attempts, 1, "still backing off -> not retried on every flush")

        try await flusher.flush(now: t0.addingTimeInterval(3))    // backoff elapsed -> retried, fails again
        q = try await s.pendingMutations()
        XCTAssertEqual(q.first?.attempts, 2, "backoff elapsed -> retried")
    }

    func testPermanentRevertsAndDequeues() async throws {
        let s = try await store()
        try await s.archive(messageID: "M3")   // removes INBOX locally
        let beforeInbox = try await s.messages(withLabel: "INBOX")
        XCTAssertFalse(beforeInbox.contains { $0.id == "M3" })
        let api = FakeGmailAPI()
        api.modifyBehavior["M3"] = .http(status: 400, body: "bad")
        try await MutationFlusher(api: api, store: s).flush()
        let pending = try await s.pendingMutations()
        XCTAssertTrue(pending.isEmpty)
        let afterInbox = try await s.messages(withLabel: "INBOX")
        XCTAssertTrue(afterInbox.contains { $0.id == "M3" })   // rolled back
    }

    /// A permanently rejected mutation naming a label that has since been DELETED must still leave the
    /// queue, and everything behind it must still flush.
    ///
    /// The revert upserts a `message_label` row and `labelId` is a NOT NULL FK, so once labels could be
    /// deleted (GRE-485) that throw landed INSIDE the permanent-failure catch: `deleteMutation` was
    /// skipped, the row kept no attempts bump and no `lastAttemptAt`, `shouldAttempt` stayed true
    /// forever, and every later flush aborted on the same entry. One poisoned queue head silently
    /// stopped every subsequent triage action from ever reaching Gmail, with `LiveFlush`'s `try?`
    /// swallowing it (review C1).
    func testAPermanentFailureNamingADeletedLabelDoesNotWedgeTheQueue() async throws {
        let s = try await store()
        try await s.upsertLabels([Label(id: "Label_9", name: "Work", type: "user")])
        try await s.upsertMessageLabels([MessageLabel(messageId: "M1", labelId: "Label_9")])
        // Move out of Work while offline. Since GRE-392 "Move to" removes the label you are viewing,
        // so this is the ordinary path rather than an exotic one.
        try await s.applyLabelChange(messageID: "M1", add: ["STARRED"], remove: ["Label_9"])
        try await s.archive(messageID: "M2")          // an ordinary action queued behind it
        try await s.deleteLabel(id: "Label_9", accountId: Account.migratedID)        // deleted in Gmail, reconciled away locally
        let api = FakeGmailAPI()
        api.modifyBehavior["M1"] = .http(status: 400, body: "Invalid label: Label_9")

        try await MutationFlusher(api: api, store: s).flush()

        let pending = try await s.pendingMutations()
        XCTAssertTrue(pending.isEmpty, "the rejected entry stayed queued and blocked everything behind it")
        XCTAssertTrue(api.modifiedIDs.contains("M2"), "the archive behind it never reached Gmail")
    }

    // MARK: - reporting a permanent rejection (GRE-415)

    /// The whole point of GRE-415: a caller has to be able to learn that a local change was undone.
    /// Before this, the revert and the dequeue happened in silence and `LiveFlush`'s `try?` made sure
    /// nothing above ever knew.
    func testAPermanentRejectionIsReportedToTheCaller() async throws {
        let s = try await store()
        try await s.archive(messageID: "M3")   // removes INBOX locally
        let api = FakeGmailAPI()
        api.modifyBehavior["M3"] = .http(status: 400, body: #"{"error":{"message":"Invalid label"}}"#)

        let rejected = try await MutationFlusher(api: api, store: s).flush()

        XCTAssertEqual(rejected.count, 1)
        XCTAssertEqual(rejected.first?.messageID, "M3")
        XCTAssertEqual(rejected.first?.kind, .labels)
        XCTAssertEqual(rejected.first?.removedLabelIDs, ["INBOX"])
        XCTAssertEqual(rejected.first?.addedLabelIDs, [])
        // Gmail's own words, not Foundation's "The operation couldn't be completed."
        XCTAssertEqual(rejected.first?.reason.contains("Invalid label"), true,
                       "the reason should carry Gmail's message, got: \(rejected.first?.reason ?? "nil")")
    }

    /// A transient failure must report NOTHING. The mutation is still queued and will be retried, so
    /// telling the user their change was undone would be a lie that the next flush contradicts.
    func testARetryableFailureIsNotReported() async throws {
        let s = try await store()
        try await s.setStarred(messageID: "M2", true)
        let api = FakeGmailAPI()
        api.modifyBehavior["M2"] = .http(status: 503, body: "")

        let rejected = try await MutationFlusher(api: api, store: s).flush()

        XCTAssertTrue(rejected.isEmpty)
        let q = try await s.pendingMutations()
        XCTAssertEqual(q.count, 1, "still queued, which is why there is nothing to report")
    }

    func testASuccessfulFlushReportsNothing() async throws {
        let s = try await store()
        try await s.setStarred(messageID: "M1", true)
        let api = FakeGmailAPI()

        let rejected = try await MutationFlusher(api: api, store: s).flush()

        XCTAssertTrue(rejected.isEmpty)
    }

    /// The revert is best-effort (it skips a label Gmail has since deleted, and it is wrapped in
    /// `try?` besides), but the report is not conditional on it. The user watched the action come
    /// back either way, and a report that only fires when we could tidy up locally would describe our
    /// bookkeeping rather than their mail.
    func testARejectionIsReportedEvenWhenItsRevertRestoresNothing() async throws {
        let s = try await store()
        try await s.upsertLabels([Label(id: "Label_9", name: "Work", type: "user")])
        try await s.upsertMessageLabels([MessageLabel(messageId: "M1", labelId: "Label_9")])
        try await s.applyLabelChange(messageID: "M1", add: ["STARRED"], remove: ["Label_9"])
        try await s.deleteLabel(id: "Label_9", accountId: Account.migratedID)   // deleted in Gmail, reconciled away locally
        let api = FakeGmailAPI()
        api.modifyBehavior["M1"] = .http(status: 400, body: "Invalid label: Label_9")

        let rejected = try await MutationFlusher(api: api, store: s).flush()

        XCTAssertEqual(rejected.map(\.messageID), ["M1"])
    }

    /// Every rejection on one pass is reported, in the order the queue sent them, so a caller can
    /// tell "one thing failed" from "the whole batch did".
    func testEveryRejectionOnOnePassIsReportedInQueueOrder() async throws {
        let s = try await store()
        try await s.archive(messageID: "M1")
        try await s.archive(messageID: "M2")
        let api = FakeGmailAPI()
        api.modifyBehavior["M1"] = .http(status: 400, body: "bad")
        api.modifyBehavior["M2"] = .http(status: 400, body: "bad")

        let rejected = try await MutationFlusher(api: api, store: s).flush()

        XCTAssertEqual(rejected.map(\.messageID), ["M1", "M2"])
    }
}
