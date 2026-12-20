import XCTest
import GmailAPI
import MailStore
@testable import GmailSync

final class SyncEngineTests: XCTestCase {
    private func meta(_ id: String, thread: String) -> GmailMessageMeta {
        GmailMessageMeta(id: id, threadId: thread, labelIds: ["INBOX"], snippet: nil,
                         internalDate: "1700000000000", sizeEstimate: nil, payload: nil)
    }

    func testFullSyncPopulatesStore() async throws {
        let api = FakeGmailAPI()
        api.messages = [meta("M1", thread: "T1"), meta("M2", thread: "T1")]
        let store = try MailStore()
        let engine = SyncEngine(api: api, store: store)
        try await engine.fullSync()
        let ids = try await store.messages(withLabel: "INBOX").map(\.id).sorted()
        XCTAssertEqual(ids, ["M1", "M2"])
        let hid = try await store.syncState()?.historyId
        XCTAssertEqual(hid, "100")
        let v = try await engine.verify()
        XCTAssertEqual(v.missing, 0)
        XCTAssertEqual(v.extra, 0)
    }

    final class Ticks: @unchecked Sendable {   // onProgress is called sequentially by the sync loop
        private(set) var items: [(done: Int, total: Int)] = []
        func record(_ done: Int, _ total: Int) { items.append((done, total)) }
    }

    func testFullSyncReportsProgress() async throws {
        let api = FakeGmailAPI()
        api.messages = (1...5).map { meta("M\($0)", thread: "T\($0)") }
        let store = try MailStore()
        let engine = SyncEngine(api: api, store: store)
        let ticks = Ticks()
        try await engine.fullSync(onProgress: { done, total in ticks.record(done, total) })

        XCTAssertFalse(ticks.items.isEmpty, "progress should be reported")
        XCTAssertEqual(ticks.items.last?.done, 5)           // ends at all messages done
        XCTAssertEqual(ticks.items.last?.total, 5)
        XCTAssertTrue(ticks.items.allSatisfy { $0.total == 5 })            // total stable
        XCTAssertEqual(ticks.items.map(\.done), ticks.items.map(\.done).sorted())   // monotonic
        // chunked ingest still populates the store
        let stored = try await store.allMessageIDs().sorted()
        XCTAssertEqual(stored, ["M1", "M2", "M3", "M4", "M5"])
    }

    func testDeltaAddsAndDeletes() async throws {
        let api = FakeGmailAPI()
        api.messages = [meta("M1", thread: "T1")]
        let store = try MailStore()
        let engine = SyncEngine(api: api, store: store)
        try await engine.fullSync()
        // M2 arrives, M1 deleted.
        api.messages = [meta("M2", thread: "T2")]
        api.historyRecords = [GmailHistoryRecord(messagesAdded: [.init(message: .init(id: "M2"))],
                                                 messagesDeleted: [.init(message: .init(id: "M1"))])]
        try await engine.incrementalDelta()
        let ids = try await store.allMessageIDs().sorted()
        XCTAssertEqual(ids, ["M2"])
        let hid = try await store.syncState()?.historyId
        XCTAssertEqual(hid, "200")
        let v = try await engine.verify()
        XCTAssertEqual(v.missing, 0)
        XCTAssertEqual(v.extra, 0)
    }

    /// Overnight perf P5: a delta that brought nothing writes nothing, so the store's change
    /// generation holds still and the app's idle tick can skip its reloads. The cursor is written only
    /// when Gmail moved it.
    func testAnIdleDeltaWritesNothingAndKeepsTheCursor() async throws {
        let api = FakeGmailAPI()
        api.messages = [meta("M1", thread: "T1")]
        let store = try MailStore()
        let engine = SyncEngine(api: api, store: store)
        try await engine.fullSync()
        let cursor = try await store.syncState()?.historyId
        api.historyRecords = []
        api.newHistoryId = cursor
        let before = store.changeGeneration
        try await engine.incrementalDelta()
        XCTAssertEqual(store.changeGeneration, before, "an empty delta changed the store")
        api.newHistoryId = nil   // Gmail omitted the id: the old cursor stays
        try await engine.incrementalDelta()
        let kept = try await store.syncState()?.historyId
        XCTAssertEqual(kept, cursor)
        api.newHistoryId = "999"   // moved with no records: still recorded, still not a mail change
        try await engine.incrementalDelta()
        let moved = try await store.syncState()?.historyId
        XCTAssertEqual(moved, "999")
        XCTAssertEqual(store.changeGeneration, before)
    }

    func testDeltaHistoryTooOldFallsBackToFullSync() async throws {
        let api = FakeGmailAPI()
        api.messages = [meta("M1", thread: "T1")]
        let store = try MailStore()
        let engine = SyncEngine(api: api, store: store)
        try await engine.fullSync()
        // Watermark is now "too old": history throws; server state has moved on.
        api.messages = [meta("M1", thread: "T1"), meta("M9", thread: "T9")]
        api.throwHistoryTooOld = true
        try await engine.incrementalDelta()   // must fall back to full sync
        let ids = try await store.allMessageIDs().sorted()
        XCTAssertEqual(ids, ["M1", "M9"])
        let v = try await engine.verify()
        XCTAssertEqual(v.missing, 0)
        XCTAssertEqual(v.extra, 0)
    }
}
