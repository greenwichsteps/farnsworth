import XCTest
@testable import GmailSync
import GmailAPI
import MailStore

/// A search must not leave a partial conversation behind (GRE-433).
///
/// Gmail matches MESSAGES, so pressing Enter can ingest one message of a twelve-message thread. The
/// row would then show a message count of 1 and the oldest LOCAL subject, and the reading pane would
/// render a truncated conversation with nothing saying it was truncated.
final class CompleteThreadsTests: XCTestCase {
    private func engine(_ api: FakeGmailAPI) throws -> (SyncEngine, MailStore) {
        let store = try MailStore()
        return (SyncEngine(api: api, store: store), store)
    }

    private func meta(_ id: String, thread: String) -> GmailMessageMeta {
        GmailMessageMeta(id: id, threadId: thread, labelIds: ["INBOX"], internalDate: "1000")
    }

    func testAThreadTheStoreHasNeverSeenIsPulledWhole() async throws {
        let api = FakeGmailAPI()
        api.messages = ["hit", "sibling1", "sibling2"].map { meta($0, thread: "T1") }
        api.threadMessages["T1"] = ["hit", "sibling1", "sibling2"]
        let (engine, store) = try engine(api)

        try await engine.ingestMessages(ids: ["hit"])       // what a search does today
        try await engine.completeThreadsNewlySeen(fromMessageIDs: ["hit"])

        let local = try await store.messages(inThread: "T1").map(\.id).sorted()
        XCTAssertEqual(local, ["hit", "sibling1", "sibling2"], "the conversation stayed truncated")
    }

    /// The cost control, and the reason this is affordable at all: the issue's own estimate of one
    /// `threads.get` per hit up to the 200 cap is not obviously acceptable. A thread the store already
    /// holds came from `fullSync` or a delta and is complete, so a synced mailbox pays nothing.
    func testAThreadTheStoreAlreadyHoldsCostsNoExtraCall() async throws {
        let api = FakeGmailAPI()
        api.messages = ["old", "hit"].map { meta($0, thread: "T1") }
        api.threadMessages["T1"] = ["old", "hit"]
        let (engine, _) = try engine(api)
        try await engine.ingestMessages(ids: ["old"])       // the thread is already known
        api.threadFetchesReset()

        try await engine.ingestMessages(ids: ["hit"])
        try await engine.completeThreadsNewlySeen(fromMessageIDs: ["hit"])

        XCTAssertEqual(api.threadFetches, [], "a thread the store already held was fetched again")
    }

    /// One fetch per NEW thread, not one per hit.
    func testTwoHitsInOneNewThreadCostOneFetch() async throws {
        let api = FakeGmailAPI()
        api.messages = ["a", "b", "c"].map { meta($0, thread: "T1") }
        api.threadMessages["T1"] = ["a", "b", "c"]
        let (engine, _) = try engine(api)

        try await engine.ingestMessages(ids: ["a", "b"])
        try await engine.completeThreadsNewlySeen(fromMessageIDs: ["a", "b"])

        XCTAssertEqual(api.threadFetches, ["T1"])
    }

    /// A single-message thread is already whole; re-ingesting it would be calls for nothing. The
    /// guarantee comes from `ingestMessages` returning on an empty list rather than from a guard
    /// here, which is why this pins the BEHAVIOUR and not a particular line.
    func testACompleteNewThreadIngestsNothingFurther() async throws {
        let api = FakeGmailAPI()
        api.messages = [meta("only", thread: "T1")]
        api.threadMessages["T1"] = ["only"]
        let (engine, store) = try engine(api)
        try await engine.ingestMessages(ids: ["only"])
        api.metadataRequestsReset()

        try await engine.completeThreadsNewlySeen(fromMessageIDs: ["only"])

        XCTAssertEqual(api.metadataRequests, [], "it re-ingested a thread that was already whole")
        let local = try await store.messages(inThread: "T1").count
        XCTAssertEqual(local, 1)
    }

    func testNothingInNothingOut() async throws {
        let api = FakeGmailAPI()
        let (engine, _) = try engine(api)
        try await engine.completeThreadsNewlySeen(fromMessageIDs: [])
        XCTAssertEqual(api.threadFetches, [])
    }
}
