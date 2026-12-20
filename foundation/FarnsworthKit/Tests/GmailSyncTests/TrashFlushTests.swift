import XCTest
import GmailAPI
import MailStore
@testable import GmailSync

final class TrashFlushTests: XCTestCase {
    private func store() async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertLabels([Label(id: "INBOX", name: "Inbox", type: "system"),
                                  Label(id: "TRASH", name: "Trash", type: "system")])
        try await s.upsertThreads([Thread(id: "T1")])
        try await s.upsertMessages([Message(id: "M1", threadId: "T1"), Message(id: "M2", threadId: "T1"),
                                    Message(id: "M3", threadId: "T1")])
        try await s.upsertMessageLabels([MessageLabel(messageId: "M1", labelId: "INBOX"),
                                         MessageLabel(messageId: "M2", labelId: "INBOX"),
                                         MessageLabel(messageId: "M3", labelId: "INBOX")])
        return s
    }

    func testTrashSuccessCallsTrashEndpointAndDequeues() async throws {
        let s = try await store()
        try await s.trash(messageID: "M1")
        let api = FakeGmailAPI()
        try await MutationFlusher(api: api, store: s).flush()
        XCTAssertEqual(api.trashedIDs, ["M1"])
        XCTAssertTrue(api.modifiedIDs.isEmpty)                  // used the trash endpoint, not modify
        let pending = try await s.pendingMutations()            // bind locals: no `try await` inside an XCTAssert autoclosure
        XCTAssertTrue(pending.isEmpty)
    }

    func testTrashRetryableRetainsAndBumps() async throws {
        let s = try await store()
        try await s.trash(messageID: "M2")
        let api = FakeGmailAPI()
        api.trashBehavior["M2"] = .http(status: 503, body: "")
        try await MutationFlusher(api: api, store: s).flush()
        let q = try await s.pendingMutations()
        XCTAssertEqual(q.map(\.messageId), ["M2"])
        XCTAssertEqual(q.first?.attempts, 1)
    }

    func testTrashPermanentRevertsLocalAndDequeues() async throws {
        let s = try await store()
        try await s.trash(messageID: "M3")
        let beforeTrash = try await s.messages(withLabel: "TRASH")
        XCTAssertTrue(beforeTrash.contains { $0.id == "M3" })   // optimistic
        let api = FakeGmailAPI()
        api.trashBehavior["M3"] = .http(status: 400, body: "bad")
        try await MutationFlusher(api: api, store: s).flush()
        let pending = try await s.pendingMutations()
        let afterTrash = try await s.messages(withLabel: "TRASH")
        let afterInbox = try await s.messages(withLabel: "INBOX")
        XCTAssertTrue(pending.isEmpty)
        XCTAssertFalse(afterTrash.contains { $0.id == "M3" })   // reverted
        XCTAssertTrue(afterInbox.contains { $0.id == "M3" })    // INBOX restored
    }

    /// Put Back has to put the message somewhere. Gmail's `messages.untrash` removes TRASH and does
    /// NOT restore INBOX (verified against the live account 2026-09-22, after the founder reported a
    /// restored message reachable only through All Mail), so the flusher applies the queued add as
    /// well. Without it the authoritative re-ingest correctly strips the optimistic INBOX and the
    /// message ends up with no folder at all.
    func testUntrashAlsoPutsTheMessageBackInTheInbox() async throws {
        let s = try await store()
        try await s.trash(messageID: "M1")
        try await s.untrash(messageID: "M1")
        let api = FakeGmailAPI()
        try await MutationFlusher(api: api, store: s).flush()

        XCTAssertEqual(api.untrashedIDs, ["M1"])
        let restore = api.modifyCalls.first { $0.id == "M1" && $0.add.contains("INBOX") }
        XCTAssertNotNil(restore, "untrash reached Gmail but nothing put the message back in a folder")
        XCTAssertEqual(restore?.remove, [], "Put Back must not strip anything; untrash already did")
    }

    /// A DRAFT never had INBOX and belongs in Drafts (GRE-481), so its queued add is empty and the
    /// flusher must not invent one.
    func testUntrashingADraftDoesNotFileItInTheInbox() async throws {
        let s = try await store()
        try await s.upsertLabels([Label(id: "DRAFT", name: "Drafts", type: "system")])
        try await s.upsertMessageLabels([MessageLabel(messageId: "M2", labelId: "DRAFT")])
        try await s.trash(messageID: "M2")
        try await s.untrash(messageID: "M2")
        let api = FakeGmailAPI()
        try await MutationFlusher(api: api, store: s).flush()

        XCTAssertEqual(api.untrashedIDs, ["M2"])
        XCTAssertTrue(api.modifyCalls.filter { $0.id == "M2" }.isEmpty,
                      "a restored draft was filed into the Inbox")
    }

    /// A rejection has to name the operation the user actually performed (GRE-415). The queue's three
    /// operations reach three different endpoints, and a caller that reads only the label lists would
    /// describe a rejected trash as "add TRASH, remove INBOX", which is what the entry says and not
    /// what the user pressed.
    func testARejectedTrashIsReportedAsATrash() async throws {
        let s = try await store()
        try await s.trash(messageID: "M3")
        let api = FakeGmailAPI()
        api.trashBehavior["M3"] = .http(status: 400, body: "bad")

        let rejected = try await MutationFlusher(api: api, store: s).flush()

        XCTAssertEqual(rejected.map(\.kind), [.trash])
    }

    func testARejectedUntrashIsReportedAsAnUntrash() async throws {
        let s = try await store()
        try await s.trash(messageID: "M3")
        try await MutationFlusher(api: FakeGmailAPI(), store: s).flush()   // drain the trash entry
        try await s.untrash(messageID: "M3")
        let api = FakeGmailAPI()
        // The fake dispatches trash and untrash through the one `trashBehavior` map; the only entry
        // left in the queue by this point is the untrash, so this can only reject that.
        api.trashBehavior["M3"] = .http(status: 400, body: "bad")

        let rejected = try await MutationFlusher(api: api, store: s).flush()

        XCTAssertEqual(rejected.map(\.kind), [.untrash])
    }

    // MARK: - one message's changes reach Gmail in queue order (review 2-actions-undo #1)

    /// Move to Trash fails for a moment (offline, 429, 5xx), then the user presses Undo. If the untrash
    /// went first it would be a no-op in Gmail and the trash would land after it: the mail ends up in
    /// Gmail's Trash (emptied after 30 days) while Farnsworth shows it restored. Inside one pass, a
    /// transient failure has to hold back every later entry for the same message.
    func testAnUndoneTrashThatFailedThisPassIsNotSentAheadOfTheTrash() async throws {
        let s = try await store()
        _ = try await s.trash(messageID: "M1")
        _ = try await s.untrash(messageID: "M1")
        let api = FakeGmailAPI()
        api.trashBehavior["M1"] = .http(status: 503, body: "")
        api.untrashBehavior = [:]

        try await MutationFlusher(api: api, store: s).flush()

        XCTAssertEqual(api.trashLog, [], "the untrash was sent while the trash before it was still queued")
        XCTAssertTrue(api.modifyCalls.isEmpty)
        let q = try await s.pendingMutations()
        XCTAssertEqual(q.map(\.operation), ["trash", "untrash"])
        XCTAssertEqual(q.map(\.attempts), [1, 0], "the held entry was not attempted, so it keeps no failure")
    }

    /// The same pair across passes: the trash sits in its backoff window when the Undo's own flush runs.
    /// Skipping the trash for now must skip the untrash too, and once the window passes both go, in order.
    func testAnUndoneTrashInsideItsBackoffWindowWaitsForTheTrash() async throws {
        let s = try await store()
        let t0 = Date(timeIntervalSince1970: 1000)
        let api = FakeGmailAPI()
        let flusher = MutationFlusher(api: api, store: s)
        _ = try await s.trash(messageID: "M1")
        api.trashBehavior["M1"] = .http(status: 503, body: "")
        try await flusher.flush(now: t0)                          // the trash fails, backs off 2 s

        api.trashBehavior = [:]                                   // Gmail is back
        _ = try await s.untrash(messageID: "M1")                  // the user presses Undo
        try await flusher.flush(now: t0.addingTimeInterval(1))    // still inside the trash's window

        XCTAssertEqual(api.trashLog, [], "the untrash jumped ahead of the trash still backing off")

        try await flusher.flush(now: t0.addingTimeInterval(3))    // window over: both, in queue order
        XCTAssertEqual(api.trashLog, ["trash:M1", "untrash:M1"])
        let q = try await s.pendingMutations()
        XCTAssertTrue(q.isEmpty)
    }

    /// Holding one message back must not hold back anyone else's.
    func testAHeldMessageDoesNotHoldBackOtherMessages() async throws {
        let s = try await store()
        _ = try await s.trash(messageID: "M1")
        _ = try await s.trash(messageID: "M2")
        _ = try await s.untrash(messageID: "M1")
        let api = FakeGmailAPI()
        api.trashBehavior["M1"] = .http(status: 503, body: "")
        api.untrashBehavior = [:]

        try await MutationFlusher(api: api, store: s).flush()

        XCTAssertEqual(api.trashLog, ["trash:M2"])
    }
}
