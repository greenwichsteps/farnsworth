import XCTest
@testable import MailStore

final class OutboxStoreTests: XCTestCase {
    private func store() async throws -> MailStore { try MailStore() }
    private func entry(_ id: String, _ created: Double) -> OutboxEntry {
        OutboxEntry(id: id, draftId: nil, threadId: nil, toSummary: "a@b.com", subject: "Hi",
                    status: "queued", attempts: 0, lastError: nil, createdAt: Date(timeIntervalSince1970: created))
    }

    func testInsertListOrderedByCreatedAt() async throws {
        let s = try await store()
        try await s.insertOutbox(entry("2", 200)); try await s.insertOutbox(entry("1", 100))
        let all = try await s.outboxEntries()
        XCTAssertEqual(all.map(\.id), ["1", "2"])        // oldest first
        let count = try await s.outboxCount(accounts: [Account.migratedID])
        XCTAssertEqual(count, 2)
    }
    func testSetDraftIdAndStatus() async throws {
        let s = try await store()
        try await s.insertOutbox(entry("1", 100))
        try await s.setOutboxDraftId(id: "1", draftId: "draft-9")
        try await s.setOutboxStatus(id: "1", status: "failed", attempts: 3, lastError: "boom")
        let e = try await s.outboxEntries().first
        XCTAssertEqual(e?.draftId, "draft-9")
        XCTAssertEqual(e?.status, "failed"); XCTAssertEqual(e?.attempts, 3); XCTAssertEqual(e?.lastError, "boom")
    }
    func testDelete() async throws {
        let s = try await store()
        try await s.insertOutbox(entry("1", 100))
        try await s.deleteOutboxEntry(id: "1")
        let count = try await s.outboxCount(accounts: [Account.migratedID])
        XCTAssertEqual(count, 0)
    }
    func testClaimIsExclusive() async throws {
        let s = try await store()
        try await s.insertOutbox(entry("1", 100))
        let first = try await s.claimOutboxForSending(id: "1")
        XCTAssertTrue(first)
        let second = try await s.claimOutboxForSending(id: "1")
        XCTAssertFalse(second)
    }
    /// Review 3-compose-send #5: only the first call in a store's life resets anything.
    func testResetSendingRowsOnceRunsOnlyOnce() async throws {
        let s = try await store()
        try await s.insertOutbox(entry("1", 100))
        try await s.setOutboxStatus(id: "1", status: "sending", attempts: 0, lastError: nil)
        let ran = try await s.resetSendingOutboxRowsOnce()
        XCTAssertTrue(ran)
        let afterFirst = try await s.outboxEntries().first?.status
        XCTAssertEqual(afterFirst, "queued")
        _ = try await s.claimOutboxForSending(id: "1")
        let again = try await s.resetSendingOutboxRowsOnce()
        XCTAssertFalse(again)
        let afterSecond = try await s.outboxEntries().first?.status
        XCTAssertEqual(afterSecond, "sending")
    }
    func testResetSendingRows() async throws {
        let s = try await store()
        try await s.insertOutbox(entry("1", 100))
        try await s.setOutboxStatus(id: "1", status: "sending", attempts: 0, lastError: nil)
        try await s.resetSendingOutboxRows()
        let e = try await s.outboxEntries().first
        XCTAssertEqual(e?.status, "queued")
    }
}
