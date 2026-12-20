import XCTest
@testable import FarnsworthUI
import MailStore

/// Two accounts holding the same thread `T` and message `M`, both in scope (the unified default).
/// A: "A mail", INBOX + UNREAD. B: "B mail", INBOX + UNREAD + STARRED. Every test acts on B.
///
/// This is the headline fixture for the whole bare-id-scoping slice (design §5): every triage route,
/// undo, drag-and-drop and notification path acted on through it, on a colliding id, exercises exactly
/// the defect §1 describes. A caller that resolves the account any way other than reading it off the
/// target itself (`scopedAccounts.first`, `Account.migratedID`, a stale lookup) is caught here because
/// A's row is never touched and B's queue is never empty.
@MainActor
final class CollidingTargetTests: XCTestCase {
    let a = Account.migratedID, b = "second"
    var tA: MailTarget { .thread(account: a, id: "T") }
    var mA: MailTarget { .message(account: a, id: "M") }
    var tB: MailTarget { .thread(account: b, id: "T") }
    var mB: MailTarget { .message(account: b, id: "M") }

    func fixture() async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertAccount(Account(id: a, email: "a@example.com", sortIndex: 0))
        try await s.upsertAccount(Account(id: b, email: "b@example.com", sortIndex: 1))
        var labels: [Label] = []
        for acct in [a, b] {
            for id in ["INBOX", "UNREAD", "STARRED", "TRASH", "SPAM", "DRAFT"] {
                labels.append(Label(id: id, name: id, type: "system", accountId: acct))
            }
        }
        labels.append(Label(id: "Label_1", name: "Work", type: "user", accountId: b))
        try await s.upsertLabels(labels)
        try await s.upsertThreads([Thread(id: "T", accountId: a), Thread(id: "T", accountId: b)])
        try await s.upsertMessages([
            Message(id: "M", threadId: "T", subject: "A mail", internalDate: Date(timeIntervalSince1970: 1), accountId: a),
            Message(id: "M", threadId: "T", subject: "B mail", internalDate: Date(timeIntervalSince1970: 2), accountId: b),
        ])
        try await s.upsertMessageLabels(
            ["INBOX", "UNREAD"].map { MessageLabel(messageId: "M", labelId: $0, accountId: a) } +
            ["INBOX", "UNREAD", "STARRED"].map { MessageLabel(messageId: "M", labelId: $0, accountId: b) })
        return s
    }

    func coordinator(_ s: MailStore) async -> MailboxCoordinator {
        let c = MailboxCoordinator(store: s, scopeDefaults: .transient())
        await c.start()
        XCTAssertEqual(c.scopedAccounts, [a, b])
        return c
    }

    func assertAUntouched(_ s: MailStore, file: StaticString = #filePath, line: UInt = #line) async throws {
        let labels = try await s.labelIDs(forMessage: "M", accountId: a)
        XCTAssertEqual(labels, ["INBOX", "UNREAD"], "A's message changed", file: file, line: line)
        let queued = try await s.pendingMutations(accountId: a)
        XCTAssertTrue(queued.isEmpty, "a mutation was queued for A's Gmail", file: file, line: line)
    }

    func testTheListShowsBothAsSeparateRows() async throws {
        let c = await coordinator(try await fixture())
        await c.select(item: .systemLabel(id: "INBOX", name: "Inbox"))
        XCTAssertEqual(Set(c.list.rows.map(\.id)), [.thread(account: a, id: "T"), tB])
    }

    func testArchiveTrashStarReadMoveAndRecategorizeActOnlyOnB() async throws {
        // The Label menu's single-target `applyLabel(_:label:)` (not the system-label-only
        // `applyLabel(_:labelID:)`, which refuses a USER label id like "Label_1" outright): this is
        // the real API a Label-menu action on a user label goes through.
        let work = UserLabel(account: b, labelID: "Label_1", name: "Work")
        let actions: [(String, (MailboxCoordinator) async -> Void)] = [
            ("archive", { await $0.archive(self.tB) }),
            ("trash", { await $0.perform(TrashAction.trash, on: self.tB) }),
            ("toggleStar", { await $0.toggleStar(self.tB) }),
            ("toggleRead", { await $0.toggleRead(self.tB) }),
            ("applyLabel", { await $0.applyLabel(self.tB, label: work) }),
            ("archive message", { await $0.archive(self.mB) }),
        ]
        for (name, act) in actions {
            let s = try await fixture()
            let c = await coordinator(s)
            await act(c)
            try await assertAUntouched(s)
            let queuedB = try await s.pendingMutations(accountId: b)
            XCTAssertFalse(queuedB.isEmpty, "\(name) queued nothing for B")
        }
    }

    /// `setListMode`'s remap must stay within the selected target's own account: B's copy of "T"/"M" is
    /// the newer one (`internalDate`), so a bare-id match on `list.rows.first { $0.threadID == id }`
    /// would pick B's row when A's was selected (final review, bare-id-scoping).
    func testModeSwitchKeepsTheSelectedAccount() async throws {
        let s = try await fixture()
        let c = await coordinator(s)
        await c.select(tA)
        XCTAssertEqual(c.selectedTarget, tA)
        await c.setListMode(.messages)
        XCTAssertEqual(c.selectedTarget, mA)
        await c.setListMode(.conversations)
        XCTAssertEqual(c.selectedTarget, tA)
    }

    func testOpeningBMarksOnlyBRead() async throws {
        let s = try await fixture()
        let c = await coordinator(s)
        await c.select(tB)
        let bLabels = try await s.labelIDs(forMessage: "M", accountId: b)
        XCTAssertFalse(bLabels.contains("UNREAD"))
        try await assertAUntouched(s)
    }

    func testBulkSelectionActsOnlyOnB() async throws {
        let s = try await fixture()
        let c = await coordinator(s)
        c.selectFromList([tB])
        await c.archiveSelection()
        try await assertAUntouched(s)
    }

    func testUndoRestoresOnlyTheAccountItChanged() async throws {
        let s = try await fixture()
        let c = await coordinator(s)
        await c.archive(tB)
        await c.undo()
        let bLabels = try await s.labelIDs(forMessage: "M", accountId: b)
        XCTAssertTrue(bLabels.contains("INBOX"))
        let aLabels = try await s.labelIDs(forMessage: "M", accountId: a)
        XCTAssertEqual(aLabels, ["INBOX", "UNREAD"])
    }

    func testDroppingBOntoALabelLabelsOnlyB() async throws {
        let s = try await fixture()
        let c = await coordinator(s)
        let work = UserLabel(account: b, labelID: "Label_1", name: "Work")
        await c.applyDroppedTargets([MailTarget(transferString: tB.transferString)!], onto: .userLabel(work))
        let bLabels = try await s.labelIDs(forMessage: "M", accountId: b)
        XCTAssertTrue(bLabels.contains("Label_1"))
        try await assertAUntouched(s)
    }

    func testANotificationOpensItsOwnAccountsMessage() async throws {
        let s = try await fixture()
        let c = await coordinator(s)
        await c.openFromNotification(messageID: "M", accountId: b)
        XCTAssertEqual(c.selectedTarget?.accountId, b)
    }

    /// A notification posted by the build before `NewMailNotification` existed carries no account in
    /// its `userInfo`. Opening it must not guess: on a colliding id, the old lowest-wins resolution
    /// would silently open A's message under B's name. `target(from:)` is the pure decode, tested here
    /// with no notification centre and no app target in sight (`LiveNotifications` calls it for real).
    func testANotificationWithoutAnAccountOpensNothing() {
        XCTAssertNil(NewMailNotification.target(from: ["messageID": "M"]))
        XCTAssertEqual(NewMailNotification.target(from: ["messageID": "M", "accountID": "second"]),
                       MessageRef(accountId: "second", id: "M"))
    }

    /// `UNNotificationRequest.identifier` must include the account: two accounts posting the same
    /// colliding Gmail id must not replace each other's banner (final review, bare-id-scoping).
    func testTwoAccountsWithTheSameMessageIdGetDistinctIdentifiers() {
        let idA = NewMailNotification.identifier(for: MessageRef(accountId: a, id: "M"))
        let idB = NewMailNotification.identifier(for: MessageRef(accountId: b, id: "M"))
        XCTAssertNotEqual(idA, idB)
    }

    // MARK: - Task 6: the reading pane and the body/attachment fetch seams

    final class RecordingBodyFetch: BodyFetching, @unchecked Sendable {
        private let lock = NSLock()
        private var _asked: [MessageRef] = []
        var asked: [MessageRef] { lock.withLock { _asked } }
        func fetchBody(messageID: String, accountId: String) async {
            lock.withLock { _asked.append(MessageRef(accountId: accountId, id: messageID)) }
        }
    }

    /// Opening B's message must show B's own body (never A's) and fetch it with B's account, not
    /// `scopedAccounts.first` (which would be A) or `Account.migratedID`.
    func testOpeningBShowsBsMessageAndFetchesWithBsAccount() async throws {
        let s = try await fixture()
        let fetch = RecordingBodyFetch()
        let c = MailboxCoordinator(store: s, bodyFetch: fetch, scopeDefaults: .transient())
        await c.start()
        await c.select(tB)
        XCTAssertEqual(c.reading.subject, "B mail")
        XCTAssertEqual(c.reading.messages.map(\.accountId), [b])
        await c.bodyPrefetch?.value
        // A's message next to it in the list is prefetched (responsiveness pass, 2026-12-04), with A's
        // own account: each fetch names the account that owns the message, never the other one's.
        XCTAssertEqual(Set(fetch.asked), [MessageRef(accountId: b, id: "M"), MessageRef(accountId: a, id: "M")])
        XCTAssertEqual(fetch.asked.count, 2)
    }

    // MARK: - Task 7: search results carry their account

    /// A search hit is now a `MessageRef`, not a bare id, so this returns exactly what a real
    /// `LiveSearch` would report for a hit found in B's mailbox.
    struct FixedSearch: Searching {
        let hits: [MessageRef]
        func search(_ query: String, localOnly: Bool, accounts: Set<String>) async throws -> SearchOutcome {
            SearchOutcome(messages: hits, truncatedAt: nil)
        }
    }

    /// The headline defect this task closes: `MailListModel.searchRows` used to resolve a search hit's
    /// bare id against every account in scope, so a hit found only in B's mailbox also surfaced A's
    /// colliding thread "T". With the hit carrying its own account, only B's row can appear.
    func testASearchHitInBListsOnlyBsRow() async throws {
        let s = try await fixture()
        let c = MailboxCoordinator(store: s, search: FixedSearch(hits: [MessageRef(accountId: b, id: "M")]),
                                   scopeDefaults: .transient())
        await c.start()
        await c.submitSearch("mail")
        XCTAssertEqual(c.list.rows.map(\.id), [tB])
    }
}
