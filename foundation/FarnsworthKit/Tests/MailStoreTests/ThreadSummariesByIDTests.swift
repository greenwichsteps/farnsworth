import XCTest
import Foundation
@testable import MailStore

/// `threadSummaries(refs:accounts:)` backs search results (GRE-389). Search matches an arbitrary,
/// unordered set of threads, not a label, a category, or All Mail, so it needs a summary query keyed
/// on ids rather than on membership. Goes through the same `summariesViaSQL` aggregation as the other
/// list queries so it stays O(threads) rather than fetching every message (the GRE-182 perf work).
///
/// This suite used to pin the ids-based `threadSummaries(ids:accounts:)`, which matched a bare thread
/// id against every account IN `accounts` rather than an exact pair; it had no production caller once
/// `LiveSearch` and `MailListModel.searchRows` moved onto `MessageRef` pairs, and was deleted in
/// GRE-205 Task 8. Converted here to the pair-based form, one `MessageRef` per thread id under the
/// migrated account, since none of these behaviors (ordering, skipping an unknown id, an empty
/// input, carrying the full summary shape) are specific to the ids-based spelling.
final class ThreadSummariesByIDTests: XCTestCase {
    private func store() async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertLabels([Label(id: "INBOX", name: "Inbox", type: "system"),
                                  Label(id: "UNREAD", name: "Unread", type: "system")])
        try await s.upsertThreads([Thread(id: "T1"), Thread(id: "T2"), Thread(id: "T3")])
        try await s.upsertMessages([
            Message(id: "M1", threadId: "T1", sender: "a@x.com", subject: "Oldest",
                    snippet: "one", internalDate: Date(timeIntervalSince1970: 100)),
            Message(id: "M2", threadId: "T2", sender: "b@x.com", subject: "Middle",
                    snippet: "two", internalDate: Date(timeIntervalSince1970: 200)),
            Message(id: "M3", threadId: "T3", sender: "c@x.com", subject: "Newest",
                    snippet: "three", internalDate: Date(timeIntervalSince1970: 300)),
        ])
        try await s.upsertMessageLabels([
            MessageLabel(messageId: "M1", labelId: "INBOX"),
            MessageLabel(messageId: "M2", labelId: "INBOX"),
            MessageLabel(messageId: "M3", labelId: "INBOX"),
            MessageLabel(messageId: "M3", labelId: "UNREAD"),
        ])
        return s
    }

    private func refs(_ ids: String...) -> [MessageRef] {
        ids.map { MessageRef(accountId: Account.migratedID, id: $0) }
    }

    func testReturnsOnlyTheRequestedThreads() async throws {
        let s = try await store()

        let out = try await s.threadSummaries(refs: refs("T1", "T3"), accounts: [Account.migratedID])

        XCTAssertEqual(Set(out.map(\.id)), ["T1", "T3"], "T2 was not requested")
    }

    func testOrdersNewestFirstRegardlessOfInputOrder() async throws {
        // Search results are ranked by recency, and the caller passes ids in whatever order the match
        // produced. Ordering is the query's job, not the caller's.
        let s = try await store()

        let out = try await s.threadSummaries(refs: refs("T1", "T3", "T2"), accounts: [Account.migratedID])

        XCTAssertEqual(out.map(\.id), ["T3", "T2", "T1"])
    }

    func testIgnoresIDsThatAreNotInTheStore() async throws {
        // A server hit can name a thread that was never ingested. It must be skipped, not error.
        let s = try await store()

        let out = try await s.threadSummaries(refs: refs("T1", "does-not-exist"), accounts: [Account.migratedID])

        XCTAssertEqual(out.map(\.id), ["T1"])
    }

    func testEmptyInputReturnsEmpty() async throws {
        // Honest about its own reach: this pins empty-in/empty-out, and NOTHING more. It cannot detect
        // whether the `guard !refs.isEmpty` short-circuit exists, because `IN ()` is legal SQLite that
        // matches nothing (checked 2026-09-10 for the ids-based predecessor). The guard is an
        // optimisation, not a correctness fix.
        let s = try await store()

        let out = try await s.threadSummaries(refs: [], accounts: [Account.migratedID])

        XCTAssertTrue(out.isEmpty)
    }

    func testCarriesTheSameSummaryFieldsAsTheOtherListQueries() async throws {
        // Search rows render through the identical MailRow path, so the summary must be fully
        // populated — not a stripped-down variant.
        let s = try await store()

        let out = try await s.threadSummaries(refs: refs("T3"), accounts: [Account.migratedID])

        let t3 = try XCTUnwrap(out.first)
        XCTAssertEqual(t3.subject, "Newest")
        XCTAssertEqual(t3.snippet, "three")
        XCTAssertEqual(t3.messageCount, 1)
        XCTAssertEqual(t3.unreadCount, 1)
        XCTAssertEqual(Set(t3.labelIds), ["INBOX", "UNREAD"])
    }
}
