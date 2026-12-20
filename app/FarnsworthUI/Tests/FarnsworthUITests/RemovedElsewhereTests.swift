import XCTest
@testable import FarnsworthUI
import MailStore

/// GRE-517: mail archived or trashed from ANOTHER client (a phone, Gmail web) leaves the list on the
/// next sync, and the selection and reading pane must go with it (founder, 2026-09-28: clear the pane,
/// as an archive made here does). Before, a sync never pruned the selection, so the pane kept showing
/// mail the list no longer held, and ⌘⌫ acted on it.
@MainActor
final class RemovedElsewhereTests: XCTestCase {
    static let a = Account.migratedID
    static let b = "second"

    /// A delta that brings another client's change down: each named message re-ingested with its new,
    /// authoritative labels, exactly as `SyncEngine` writes them.
    actor ElsewhereSync: MailSyncing {
        let store: MailStore
        let changes: [(accountId: String, messageID: String, labels: [String])]
        init(store: MailStore, changes: [(accountId: String, messageID: String, labels: [String])]) {
            self.store = store; self.changes = changes
        }
        func initialSync(accounts: [String], onProgress: (@Sendable (Int, Int) -> Void)?) async -> [AccountSyncFailure] { [] }
        func reconcileLabels() async -> [AccountSyncFailure] { [] }
        func delta() async -> [AccountSyncFailure] {
            for c in changes {
                guard let m = try? await store.message(id: c.messageID, accountId: c.accountId) else { continue }
                try? await store.ingestSynced(threads: [], messages: [m],
                                              labels: c.labels.map { MessageLabel(messageId: c.messageID, labelId: $0,
                                                                                  accountId: c.accountId) },
                                              accountId: c.accountId)
            }
            return []
        }
    }

    /// Two accounts holding the SAME thread and message ids, both in the Inbox, plus a second thread in
    /// B. The colliding ids are the point: a prune that compared bare ids would keep B's selection alive
    /// on the strength of A's row.
    private func store() async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertAccount(Account(id: Self.a, email: "a@x.com", sortIndex: 0))
        try await s.upsertAccount(Account(id: Self.b, email: "b@x.com", sortIndex: 1))
        for acct in [Self.a, Self.b] {
            try await s.upsertLabels([Label(id: "INBOX", name: "INBOX", type: "system", accountId: acct),
                                      Label(id: "TRASH", name: "TRASH", type: "system", accountId: acct)])
            for (t, date) in [("t1", 1.0), ("t2", 2.0)] {
                try await s.upsertThreads([Thread(id: t, accountId: acct)])
                try await s.upsertMessages([Message(id: "m-\(t)", threadId: t, sender: "x@y.com", subject: "S \(t)",
                                                    internalDate: Date(timeIntervalSince1970: date), accountId: acct)])
                try await s.upsertMessageLabels([MessageLabel(messageId: "m-\(t)", labelId: "INBOX", accountId: acct)])
                try await s.setBody(MessageBody(messageId: "m-\(t)", html: nil, plain: "body", accountId: acct),
                                    messageID: "m-\(t)")
            }
        }
        return s
    }

    private func coordinator(_ s: MailStore, changes: [(accountId: String, messageID: String, labels: [String])])
        async -> MailboxCoordinator {
        let c = MailboxCoordinator(store: s, sync: ElsewhereSync(store: s, changes: changes))
        await c.start()
        await c.setScope(.all)
        await c.select(item: .systemLabel(id: "INBOX", name: "Inbox"))
        return c
    }

    func testMailArchivedElsewhereLeavesTheSelectionAndThePane() async throws {
        let s = try await store()
        let c = await coordinator(s, changes: [(Self.b, "m-t1", [])])   // B's t1 archived on the phone
        await c.select(.thread(account: Self.b, id: "t1"))
        XCTAssertEqual(c.reading.target, .thread(account: Self.b, id: "t1"), "fixture premise: it is open")

        await c.syncNow(reconcilingLabels: false)

        XCTAssertFalse(c.list.rows.map(\.id).contains(.thread(account: Self.b, id: "t1")), "fixture premise: it left the list")
        XCTAssertTrue(c.list.rows.map(\.id).contains(.thread(account: Self.a, id: "t1")),
                      "A's thread with the same id is untouched")
        XCTAssertTrue(c.selectedTargets.isEmpty, "the selection outlived its row")
        XCTAssertNil(c.reading.target, "the pane kept showing mail the list no longer holds")
        XCTAssertFalse(MailboxActionAvailability(c).canTriage, "⌘⌫ would act on the vanished conversation")
    }

    func testMailTrashedElsewhereLeavesTheSelectionAndThePane() async throws {
        let s = try await store()
        let c = await coordinator(s, changes: [(Self.b, "m-t2", ["TRASH"])])
        await c.select(.thread(account: Self.b, id: "t2"))

        await c.syncNow(reconcilingLabels: false)

        XCTAssertTrue(c.selectedTargets.isEmpty)
        XCTAssertNil(c.reading.target)
    }

    /// A sync that removes one of several selected rows keeps the others selected.
    func testOnlyTheRowsThatLeftAreDropped() async throws {
        let s = try await store()
        let c = await coordinator(s, changes: [(Self.b, "m-t1", [])])
        c.selectFromList([.thread(account: Self.b, id: "t1"), .thread(account: Self.b, id: "t2")])

        await c.syncNow(reconcilingLabels: false)

        XCTAssertEqual(c.selectedTargets, [.thread(account: Self.b, id: "t2")])
    }

    /// Review 2026-09-28 (L2): a row selected WHILE the sync's reload was reading the store. The read
    /// predates the click, so its rows can lack the row (here: it was read before the click, under a
    /// filter that only the click's own reload would protect it from). The sync's prune must not drop a
    /// selection it never saw: that flow reloads for itself.
    func testASelectionMadeDuringTheSyncsReloadSurvivesIt() async throws {
        let s = try await store()
        let c = await coordinator(s, changes: [])
        let late: MailTarget = .thread(account: Self.b, id: "t2")
        // Out of the list the reload builds, as a filter would leave it.
        try await s.removeLabel("INBOX", fromMessage: "m-t2", accountId: Self.b)
        c.list.afterMailboxFetch = { _ in c.selectFromList(late) }   // the click lands mid-reload

        await c.syncNow(reconcilingLabels: false)

        XCTAssertEqual(c.selectedTargets, [late], "the sync pruned a selection made after its reload began")
    }

    /// Review 2026-09-28 (L1): a mode switch flips the list's mode, then awaits before mapping the
    /// selection to the new kind. A sync landing in between built rows of the NEW kind and pruned the
    /// OLD kind's selection, losing the reader's place. A target of the other kind is left for the
    /// switch to map.
    func testASyncDuringAModeSwitchLeavesTheSelectionForTheSwitchToMap() async throws {
        let s = try await store()
        let c = await coordinator(s, changes: [])
        await c.select(.thread(account: Self.b, id: "t1"))
        c.list.mode = .messages   // setListMode's first step; it maps the selection after its reloads

        await c.syncNow(reconcilingLabels: false)

        XCTAssertEqual(c.selectedTargets, [.thread(account: Self.b, id: "t1")])
        XCTAssertNotNil(c.reading.target)
    }

    /// A sync that changes nothing about the open conversation leaves it open.
    func testASyncThatKeepsTheRowLeavesThePaneAlone() async throws {
        let s = try await store()
        let c = await coordinator(s, changes: [(Self.b, "m-t2", [])])   // a DIFFERENT thread leaves
        await c.select(.thread(account: Self.b, id: "t1"))

        await c.syncNow(reconcilingLabels: false)

        XCTAssertEqual(c.selectedTargets, [.thread(account: Self.b, id: "t1")])
        XCTAssertEqual(c.reading.target, .thread(account: Self.b, id: "t1"))
    }
}
