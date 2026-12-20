import XCTest
@testable import GmailSync
@testable import GmailAPI
import MailStore

/// `ingestMessages(ids:)` backs search (GRE-389). Gmail's server matches mail that was never synced
/// locally — `Search` already separates those out as `serverOnlyIDs` — and showing them means pulling
/// them into the store first, because a thread row cannot be built from a message that is not there
/// (`message.threadId` is a NOT NULL FK to `thread(id)`).
///
/// It exists rather than the caller writing its own fetch-and-upsert because the private `ingest` it
/// delegates to carries the authoritative label write AND the pending-mutation guard. A hand-rolled
/// ingest would silently drop that guard and let a search clobber an un-flushed optimistic triage.
final class IngestMessagesTests: XCTestCase {
    private func engine(_ api: FakeGmailAPI, _ store: MailStore) -> SyncEngine {
        SyncEngine(api: api, store: store)
    }

    private func seededStore() async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertLabels([Label(id: "INBOX", name: "Inbox", type: "system"),
                                  Label(id: "STARRED", name: "Starred", type: "system")])
        return s
    }

    func testFetchesAndStoresMessagesThatWereNotLocal() async throws {
        let store = try await seededStore()
        let api = FakeGmailAPI()
        api.messages = [GmailMessageMeta(id: "m-old", threadId: "t-old", labelIds: ["INBOX"])]

        try await engine(api, store).ingestMessages(ids: ["m-old"])

        let msg = try await store.message(id: "m-old")
        XCTAssertNotNil(msg, "the message must be in the store to render as a row")
        XCTAssertEqual(msg?.threadId, "t-old")
    }

    func testCreatesTheThreadRowSoTheFKHolds() async throws {
        // The thread of a server-only hit is usually absent too. Without it the message insert violates
        // the NOT NULL FK and the whole ingest throws (SQLite error 19).
        let store = try await seededStore()
        let api = FakeGmailAPI()
        api.messages = [GmailMessageMeta(id: "m-old", threadId: "t-old", labelIds: ["INBOX"])]

        try await engine(api, store).ingestMessages(ids: ["m-old"])

        // `refs:`, not the deleted ids-based `threadSummaries(ids:accounts:)` (GRE-205 Task 8).
        let summaries = try await store.threadSummaries(refs: [MessageRef(accountId: Account.migratedID, id: "t-old")],
                                                        accounts: [Account.migratedID])
        XCTAssertEqual(summaries.map(\.id), ["t-old"], "the thread must exist and summarise")
    }

    func testAppliesServerLabelsExceptToMessagesWithAnUnflushedMutation() async throws {
        // DIFFERENTIAL, and deliberately so. A test that only checks the pending message cannot tell
        // "the guard worked" from "the ingest did nothing at all" — the first version of this test
        // passed even with the guard bypassed, for exactly that reason. The control message proves the
        // ingest really did write labels; the pending one then proves the guard held.
        let store = try MailStore()
        try await store.upsertLabels([Label(id: "INBOX", name: "Inbox", type: "system")])
        try await store.upsertThreads([Thread(id: "t1"), Thread(id: "t2")])
        try await store.upsertMessages([Message(id: "pending", threadId: "t1"),
                                        Message(id: "control", threadId: "t2")])
        // Both start out of the Inbox locally; the server says both are in it.
        try await store.upsertMessageLabels([MessageLabel(messageId: "pending", labelId: "INBOX")])
        try await store.applyLabelChange(messageID: "pending", add: [], remove: ["INBOX"])  // optimistic archive

        let api = FakeGmailAPI()
        api.messages = [GmailMessageMeta(id: "pending", threadId: "t1", labelIds: ["INBOX"]),
                        GmailMessageMeta(id: "control", threadId: "t2", labelIds: ["INBOX"])]

        try await SyncEngine(api: api, store: store).ingestMessages(ids: ["pending", "control"])

        let inbox = Set(try await store.messages(withLabel: "INBOX").map(\.id))
        XCTAssertTrue(inbox.contains("control"),
                      "the ingest did not apply server labels at all — the pending assertion below would be vacuous")
        XCTAssertFalse(inbox.contains("pending"),
                       "the un-flushed optimistic archive was clobbered — the ingest guard was bypassed")
    }

    func testEmptyInputMakesNoAPICall() async throws {
        // Was vacuous: it asserted `api.messages.isEmpty` on a fixture array that was never seeded, so
        // it passed whatever the code did. Now it seeds the API and asserts on what the fake RECORDS,
        // which is the only thing that distinguishes "made no call" from "made a call that found
        // nothing".
        //
        // Still cannot detect removal of `ingestMessages`' own `guard !ids.isEmpty` — checked, and the
        // guard turns out to be REDUNDANT, since `stride(from: 0, to: 0, ...)` already yields no
        // iterations. What this does pin is the property that matters: empty input never reaches the
        // network, which would catch a future rewrite that fetched unconditionally.
        let store = try await seededStore()
        let api = FakeGmailAPI()
        api.messages = [GmailMessageMeta(id: "M9", threadId: "T9", labelIds: ["INBOX"])]

        try await engine(api, store).ingestMessages(ids: [])

        XCTAssertTrue(api.metadataRequests.isEmpty, "an empty id list must not reach the network at all")
    }
}
