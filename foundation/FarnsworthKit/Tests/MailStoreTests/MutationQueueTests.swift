import XCTest
import Foundation
@testable import MailStore

final class MutationQueueTests: XCTestCase {
    func testEnqueueFetchBumpDelete() async throws {
        let store = try MailStore()
        try await store.upsertThreads([Thread(id: "T1")])
        try await store.upsertMessages([Message(id: "M1", threadId: "T1")])
        try await store.enqueueMutation(PendingMutation(id: "Q1", messageId: "M1",
                                                        addLabelIDs: ["STARRED"], removeLabelIDs: []))
        var q = try await store.pendingMutations()
        XCTAssertEqual(q.map(\.id), ["Q1"])
        XCTAssertEqual(q.first?.addLabelIDs, ["STARRED"])

        try await store.bumpAttempts(id: "Q1")
        q = try await store.pendingMutations()
        XCTAssertEqual(q.first?.attempts, 1)

        try await store.deleteMutation(id: "Q1")
        let empty = try await store.pendingMutations()
        XCTAssertTrue(empty.isEmpty)
    }

    /// GRE-455: the flusher depends on tied timestamps coming back in insertion order, because two
    /// OPPOSING mutations on one message landing backwards at Gmail would settle it in the wrong state,
    /// and GRE-290's authoritative ingest would push that back into the store as though the user had
    /// asked for it.
    ///
    /// **This test does NOT prove the `rowid` tiebreak does anything**, and it was written believing it
    /// did. Measured: it passes with the tiebreak removed, because SQLite scans this table in rowid
    /// order anyway, so `ORDER BY createdAt` alone already returns insertion order for ties. The
    /// tiebreak is an explicit guarantee rather than a behaviour change, and no black-box test can
    /// distinguish the two while that remains true.
    ///
    /// What it IS worth keeping for: it pins the behaviour the flusher relies on, so if a future index
    /// or query plan ever makes tied rows come back in some other order, this fails and the tiebreak
    /// stops being theoretical.
    func testTiedTimestampsComeBackInInsertionOrder() async throws {
        let store = try MailStore()
        try await store.upsertThreads([Thread(id: "T1")])
        try await store.upsertMessages([Message(id: "M1", threadId: "T1")])
        let tied = Date(timeIntervalSince1970: 1_700_000_000)

        try await store.enqueueMutation(PendingMutation(id: "first", messageId: "M1",
                                                        addLabelIDs: ["STARRED"], removeLabelIDs: [],
                                                        createdAt: tied))
        try await store.enqueueMutation(PendingMutation(id: "second", messageId: "M1",
                                                        addLabelIDs: [], removeLabelIDs: ["STARRED"],
                                                        createdAt: tied))

        let q = try await store.pendingMutations()
        XCTAssertEqual(q.map(\.id), ["first", "second"],
                       "the star must be added before it is removed, or Gmail ends up starred")
    }
}
