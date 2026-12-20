import XCTest
import GmailAPI
import MailStore
@testable import GmailSync

/// GRE-534: the flush sends a run of ADJACENT identical label changes as one `batchModify`, keeping queue
/// order, and falls back to per-message sends when a batch is refused, so a rejection is still reverted and
/// reported for exactly the message Gmail refused.
final class MutationFlusherBatchTests: XCTestCase {
    /// `n` Inbox messages, M0..M(n-1), in one thread.
    private func store(_ n: Int) async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertLabels([Label(id: "INBOX", name: "Inbox", type: "system"),
                                  Label(id: "STARRED", name: "Starred", type: "system")])
        try await s.upsertThreads([Thread(id: "T")])
        let ids = (0..<n).map { "M\($0)" }
        try await s.upsertMessages(ids.map { Message(id: $0, threadId: "T") })
        try await s.upsertMessageLabels(ids.map { MessageLabel(messageId: $0, labelId: "INBOX") })
        return s
    }

    func testNinetyArchivesAreOneBatchCall() async throws {
        let s = try await store(90)
        for i in 0..<90 { try await s.archive(messageID: "M\(i)") }
        let api = FakeGmailAPI()
        try await MutationFlusher(api: api, store: s).flush()
        XCTAssertEqual(api.batchModifyCalls.count, 1)
        XCTAssertEqual(api.batchModifyCalls.first?.ids, (0..<90).map { "M\($0)" }, "in queue order")
        XCTAssertEqual(api.batchModifyCalls.first?.remove, ["INBOX"])
        XCTAssertTrue(api.modifiedIDs.isEmpty)
        let pending = try await s.pendingMutations()
        XCTAssertTrue(pending.isEmpty)
    }

    /// Only ADJACENT equal changes merge: a different change in between ends the run, so nothing is
    /// reordered past it (an opposing change must never jump ahead of the one it undoes).
    func testADifferentChangeInBetweenEndsTheRun() async throws {
        let s = try await store(4)
        try await s.archive(messageID: "M0")
        try await s.archive(messageID: "M1")
        try await s.setStarred(messageID: "M0", true)
        try await s.archive(messageID: "M2")
        try await s.archive(messageID: "M3")
        let api = FakeGmailAPI()
        try await MutationFlusher(api: api, store: s).flush()
        XCTAssertEqual(api.batchModifyCalls.map(\.ids), [["M0", "M1"], ["M2", "M3"]])
        XCTAssertEqual(api.modifiedIDs, ["M0"], "the star, alone, between the two runs")
    }

    /// A refused batch is retried one message at a time, so only the message Gmail refuses is reverted
    /// and reported; the rest go through.
    func testARefusedBatchFallsBackToOneAtATime() async throws {
        let s = try await store(3)
        for i in 0..<3 { try await s.archive(messageID: "M\(i)") }
        let api = FakeGmailAPI()
        api.batchModifyErrors = [.http(status: 400, body: "bad")]
        api.modifyBehavior["M1"] = .http(status: 400, body: "bad")
        let rejected = try await MutationFlusher(api: api, store: s).flush()
        XCTAssertEqual(api.modifiedIDs, ["M0", "M2"])
        XCTAssertEqual(rejected.map(\.messageID), ["M1"])
        let inbox = try await s.messages(withLabel: "INBOX")
        XCTAssertEqual(inbox.map(\.id), ["M1"], "only the refused archive is undone")
        let pending = try await s.pendingMutations()
        XCTAssertTrue(pending.isEmpty)
    }

    /// A batch that merely could not reach Gmail stays queued, every entry backing off, with no
    /// per-message retries hammering a network that is down.
    func testARetryableBatchFailureKeepsEveryEntryQueued() async throws {
        let s = try await store(3)
        for i in 0..<3 { try await s.archive(messageID: "M\(i)") }
        let api = FakeGmailAPI()
        api.batchModifyErrors = [.http(status: 503, body: "")]
        try await MutationFlusher(api: api, store: s).flush()
        XCTAssertTrue(api.modifiedIDs.isEmpty)
        let pending = try await s.pendingMutations()
        XCTAssertEqual(pending.map(\.messageId), ["M0", "M1", "M2"])
        XCTAssertEqual(pending.map(\.attempts), [1, 1, 1])
    }

    /// A message deleted in Gmail does not fail the batch: Gmail skips it and answers 204 (live probe,
    /// 2026-11-03). Its entry leaves the queue with no report and no revert, and the others go through.
    func testAMessageGoneFromGmailIsSkippedNotReported() async throws {
        let s = try await store(3)
        for i in 0..<3 { try await s.archive(messageID: "M\(i)") }
        let api = FakeGmailAPI()
        api.gone = ["M1"]
        let rejected = try await MutationFlusher(api: api, store: s).flush()
        XCTAssertEqual(api.batchModifyCalls.map(\.ids), [["M0", "M1", "M2"]])
        XCTAssertTrue(api.modifiedIDs.isEmpty, "no per-message fallback")
        XCTAssertTrue(rejected.isEmpty)
        let inbox = try await s.messages(withLabel: "INBOX")
        XCTAssertTrue(inbox.isEmpty, "nothing reverted")
        let pending = try await s.pendingMutations()
        XCTAssertTrue(pending.isEmpty)
    }

    /// Gmail takes at most 1,000 ids a call.
    func testRunsAreChunkedAtAThousand() async throws {
        let s = try await store(1_500)
        for i in 0..<1_500 { try await s.archive(messageID: "M\(i)") }
        let api = FakeGmailAPI()
        try await MutationFlusher(api: api, store: s).flush()
        XCTAssertEqual(api.batchModifyCalls.map(\.ids.count), [1_000, 500])
    }

    /// A batch that fails transiently leaves every message in it queued, so a later entry for one of
    /// them (here Move to Inbox after the archive) must wait for it rather than reach Gmail first and be
    /// undone by the archive landing afterwards (review 2-actions-undo #1).
    func testATransientlyFailedBatchHoldsBackLaterChangesToItsMessages() async throws {
        let s = try await store(2)
        try await s.archive(messageID: "M0")
        try await s.archive(messageID: "M1")
        try await s.applyLabelChange(messageID: "M0", add: ["INBOX"], remove: [])
        let api = FakeGmailAPI()
        api.batchModifyErrors = [GmailError.http(status: 503, body: "")]

        try await MutationFlusher(api: api, store: s).flush()

        XCTAssertEqual(api.batchModifyCalls.count, 1)
        XCTAssertTrue(api.modifyCalls.isEmpty, "Move to Inbox went out ahead of the archive it follows")
        let q = try await s.pendingMutations()
        XCTAssertEqual(q.map(\.messageId), ["M0", "M1", "M0"])
    }
}
