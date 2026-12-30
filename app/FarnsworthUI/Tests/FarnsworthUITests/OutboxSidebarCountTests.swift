import XCTest
@testable import FarnsworthUI
import MailStore

/// The sidebar's Outbox count follows the Outbox pane at once (live, 2026-12-21: after a Discard the
/// count stayed one too high for up to 20 s, until the next periodic reload). Each action the pane
/// offers that removes a row (Discard, Cancel, Open Draft) must bring the sidebar along with it.
@MainActor
final class OutboxSidebarCountTests: XCTestCase {
    /// An outbox over the real store, so the sidebar's count (read from the store) sees what it does.
    final class StoreOutbox: Outboxing, @unchecked Sendable {
        let store: MailStore
        init(_ store: MailStore) { self.store = store }
        func enqueue(to: String, cc: String, bcc: String, subject: String, text: String?, html: String?, attachments: [ComposeAttachment], inReplyTo: String?, references: [String], threadId: String?, sendAfter: Date?, from: String?, accountId: String) async throws -> String { "" }
        func enqueueExistingDraft(draftId: String, threadId: String?, toSummary: String, subject: String, sendAfter: Date?, accountId: String) async throws -> String { "" }
        func flush() async -> [AccountSyncFailure] { [] }
        func flushIgnoringHolds() async -> [AccountSyncFailure] { [] }
        func undo(id: String) async -> Bool { false }
        func retry(id: String) async {}
        func cancel(id: String) async { try? await store.deleteOutboxEntry(id: id) }
        func prepareDraft(id: String) async -> OutboxDraftOpening { .ready(messageID: "DM", accountId: Account.migratedID) }
        func discard(id: String) async -> Bool { (try? await store.deleteOutboxEntry(id: id)) != nil }
        func entries(accounts: Set<String>) async -> [OutboxUIEntry] {
            ((try? await store.outboxListing(accountId: Account.migratedID)) ?? []).map {
                OutboxUIEntry(id: $0.entry.id, to: $0.entry.toSummary, subject: $0.entry.subject,
                              status: $0.entry.status, error: nil)
            }
        }
    }

    private func coordinatorWithOneFailedSend() async throws -> MailboxCoordinator {
        let s = try MailStore()
        try await s.upsertLabels([Label(id: "INBOX", name: "INBOX", type: "system")])
        try await s.insertOutbox(OutboxEntry(id: "o1", draftId: "d1", threadId: nil, toSummary: "a@b.example",
                                             subject: "Hi", status: "failed", attempts: 6, lastError: nil,
                                             createdAt: Date()))
        let c = MailboxCoordinator(store: s, outbox: StoreOutbox(s), scopeDefaults: .transient())
        await c.start()
        XCTAssertEqual(c.sidebar.outboxCount, 1, "precondition")
        return c
    }

    func testDiscardBringsTheSidebarCountDownAtOnce() async throws {
        let c = try await coordinatorWithOneFailedSend()
        await c.outboxList.discard(id: "o1", accounts: c.scopedAccounts)
        XCTAssertEqual(c.sidebar.outboxCount, 0)
    }

    func testCancelBringsTheSidebarCountDownAtOnce() async throws {
        let c = try await coordinatorWithOneFailedSend()
        await c.outboxList.cancel(id: "o1", accounts: c.scopedAccounts)
        XCTAssertEqual(c.sidebar.outboxCount, 0)
    }

    func testOpenDraftBringsTheSidebarCountDownAtOnce() async throws {
        let c = try await coordinatorWithOneFailedSend()
        await c.outboxList.openDraft(id: "o1", accounts: c.scopedAccounts) { _, _ in }
        XCTAssertEqual(c.sidebar.outboxCount, 0)
    }
}
