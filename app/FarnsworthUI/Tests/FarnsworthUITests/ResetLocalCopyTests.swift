import XCTest
@testable import FarnsworthUI
import MailStore

/// Reset Local Copy through the coordinator (founder, 2026-09-29), which is where sync is held off.
@MainActor
final class ResetLocalCopyCoordinatorTests: XCTestCase {
    private let a = Account.migratedID
    private let b = "second"

    /// A delta that does what a real one does last: write the account's cursor. Gated, so a test can
    /// hold it in flight while a reset is asked for.
    private actor CursorWritingSync: MailSyncing {
        let store: MailStore
        let account: String
        private var gated: Bool
        private var cont: CheckedContinuation<Void, Never>?
        private(set) var deltas = 0
        private(set) var isHeld = false
        /// Only the FIRST delta writes a cursor, so the reset's own follow-up sync cannot put one back
        /// and hide a cursor the race left behind (review, 2026-09-30).
        private let cursorOnlyOnce: Bool
        /// Failures each delta reports, in order; empty means none.
        private var failures: [[AccountSyncFailure]]
        init(store: MailStore, account: String, gated: Bool, cursorOnlyOnce: Bool = false,
             failures: [[AccountSyncFailure]] = []) {
            self.store = store; self.account = account; self.gated = gated
            self.cursorOnlyOnce = cursorOnlyOnce; self.failures = failures
        }
        func initialSync(accounts: [String], onProgress: (@Sendable (Int, Int) -> Void)?) async -> [AccountSyncFailure] { [] }
        func reconcileLabels() async -> [AccountSyncFailure] { [] }
        func delta() async -> [AccountSyncFailure] {
            deltas += 1
            // Which delta this is, taken BEFORE the gate: read after it, the held first delta saw the
            // reset's follow-up already counted and wrote nothing, so the race could not show.
            let number = deltas
            if gated {
                gated = false
                isHeld = true
                await withCheckedContinuation { cont = $0 }
                isHeld = false
            }
            if !cursorOnlyOnce || number == 1 {
                try? await store.setSyncState(SyncState(historyId: "200", accountId: account))
            }
            return failures.isEmpty ? [] : failures.removeFirst()
        }
        func release() { cont?.resume(); cont = nil }
    }

    private func store() async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertAccount(Account(id: a, email: "a@x.com", sortIndex: 0))
        try await s.upsertAccount(Account(id: b, email: "b@x.com", sortIndex: 1))
        for account in [a, b] {
            try await s.upsertLabels([Label(id: "INBOX", name: "INBOX", type: "system", accountId: account)])
            try await s.upsertThreads([Thread(id: "t", accountId: account)])
            try await s.upsertMessages([Message(id: "m", threadId: "t", sender: "x@y.com", subject: "S",
                                                internalDate: Date(timeIntervalSince1970: 1), accountId: account)])
            try await s.upsertMessageLabels([MessageLabel(messageId: "m", labelId: "INBOX", accountId: account)])
            try await s.setBody(MessageBody(messageId: "m", html: nil, plain: "b", accountId: account), messageID: "m")
            try await s.setSyncState(SyncState(historyId: "100", accountId: account))
        }
        return s
    }

    /// The hazard the coordinator exists to close: a delta in flight when the reset is asked for must
    /// finish BEFORE the delete, or its cursor lands on an empty cache and the account is never
    /// offered Phase 1 again.
    func testAResetWaitsForASyncInFlightSoItsCursorCannotSurviveTheDelete() async throws {
        let s = try await store()
        let sync = CursorWritingSync(store: s, account: a, gated: true, cursorOnlyOnce: true)
        let c = MailboxCoordinator(store: s, sync: sync)
        c.resetSyncPoll = .milliseconds(1)
        await c.start()

        async let running: Void = c.syncNow(reconcilingLabels: false)
        var waited = 0
        while !(await sync.isHeld), waited < 2000 { try? await Task.sleep(for: .milliseconds(1)); waited += 1 }
        let held = await sync.isHeld
        XCTAssertTrue(held, "the first sync never reached its gate")

        let account = a
        let reset = Task { await c.resetLocalCopy(accountId: account) }
        try? await Task.sleep(for: .milliseconds(30))
        await sync.release()
        await running
        let outcome = await reset.value

        XCTAssertEqual(outcome, .reset)
        // The hazard itself: a cursor over an empty cache. The follow-up delta writes none here, so a
        // cursor now could only be the held delta's, landed AFTER the delete.
        let missing = try await s.accountsMissingSyncState()
        XCTAssertEqual(missing, [a], "a cursor survived the reset with no mail behind it")
        let mail = try await s.messages(inThread: "t", accountId: a)
        XCTAssertTrue(mail.isEmpty, "the reset account's mail survived")
        let deltas = await sync.deltas
        // The one in flight, the reset's own fresh look at Gmail (review, 2026-10-02), and the one after
        // the delete that downloads the mail again.
        XCTAssertEqual(deltas, 3, "no sync followed the reset to download the mail again")
    }

    /// The same race without the follow-up muddying it: nothing may reach the store's delete while
    /// a sync holds the guard.
    func testNothingIsDeletedWhileASyncIsRunning() async throws {
        let s = try await store()
        let sync = CursorWritingSync(store: s, account: a, gated: true)
        let c = MailboxCoordinator(store: s, sync: sync)
        c.resetSyncPoll = .milliseconds(1)
        await c.start()

        async let running: Void = c.syncNow(reconcilingLabels: false)
        var waited = 0
        while !(await sync.isHeld), waited < 2000 { try? await Task.sleep(for: .milliseconds(1)); waited += 1 }
        let account = a
        let reset = Task { await c.resetLocalCopy(accountId: account) }
        try? await Task.sleep(for: .milliseconds(30))

        let during = try await s.messages(inThread: "t", accountId: a)
        XCTAssertFalse(during.isEmpty, "the reset deleted mail while a sync was still running")

        await sync.release()
        await running
        _ = await reset.value
    }

    func testTheResetAccountsMailLeavesTheScreenAndTheOtherAccountsStays() async throws {
        let s = try await store()
        let c = MailboxCoordinator(store: s, sync: CursorWritingSync(store: s, account: a, gated: false))
        await c.start()
        await c.select(.thread(account: a, id: "t"))
        XCTAssertEqual(c.reading.target, .thread(account: a, id: "t"))

        let outcome = await c.resetLocalCopy(accountId: a)

        XCTAssertEqual(outcome, .reset)
        XCTAssertTrue(c.selectedTargets.isEmpty)
        XCTAssertNil(c.reading.target)
        XCTAssertEqual(c.list.rows.map(\.id), [.thread(account: b, id: "t")])
    }

    /// An account whose sign-in expired could not download again, so it is not emptied.
    func testAnExpiredSignInRefusesTheReset() async throws {
        let s = try await store()
        let expired = AccountSyncFailure(accountId: a, email: "a@x.com", message: "Sign in again.", needsSignIn: true)
        // Expired on the reset's own fresh sync too, as a real token stays expired.
        let c = MailboxCoordinator(store: s, sync: CursorWritingSync(store: s, account: b, gated: false,
                                                                     failures: [[expired], [expired]]))
        await c.start()
        await c.syncNow(reconcilingLabels: false)

        let outcome = await c.resetLocalCopy(accountId: a)

        XCTAssertEqual(outcome, .needsSignIn)
        let mail = try await s.messages(inThread: "t", accountId: a)
        XCTAssertFalse(mail.isEmpty)
    }

    /// Offline, or Gmail refusing: the mail is gone from this Mac, and Settings must not say it is
    /// downloading.
    func testADownloadThatFailsIsSaidSo() async throws {
        let s = try await store()
        let offline = AccountSyncFailure(accountId: a, email: "a@x.com", message: "The Internet connection appears to be offline.")
        let c = MailboxCoordinator(store: s, sync: CursorWritingSync(store: s, account: b, gated: false,
                                                                     failures: [[], [], [offline]]))
        await c.start()
        await c.syncNow(reconcilingLabels: false)

        // Reachable when the reset looked (its own sync is clean); the download after the delete fails.
        let outcome = await c.resetLocalCopy(accountId: a)

        XCTAssertEqual(outcome, .downloadFailed("The Internet connection appears to be offline."))
        XCTAssertTrue(outcome.message.contains("Farnsworth will keep trying"))
    }

    /// Offline BEFORE the reset (founder, 2026-09-30, on a flight): the last sync could not reach
    /// Gmail for this account, so emptying it would leave no mail until the connection came back. It
    /// refuses and deletes nothing. Another account's failure refuses nothing.
    func testAnAccountThatCannotReachGmailRefusesTheReset() async throws {
        let s = try await store()
        let offline = AccountSyncFailure(accountId: a, email: "a@x.com", message: "The Internet connection appears to be offline.")
        let c = MailboxCoordinator(store: s, sync: CursorWritingSync(store: s, account: b, gated: false,
                                                                     failures: [[offline], [offline]]))
        await c.start()
        await c.syncNow(reconcilingLabels: false)

        let outcome = await c.resetLocalCopy(accountId: a)

        XCTAssertEqual(outcome, .cannotReachGmail("The Internet connection appears to be offline."))
        XCTAssertTrue(outcome.message.contains("can't reach Gmail"))
        let mail = try await s.messages(inThread: "t", accountId: a)
        XCTAssertFalse(mail.isEmpty, "an account that cannot download again was emptied")

        let other = await c.resetLocalCopy(accountId: b)
        XCTAssertNotEqual(other, .cannotReachGmail("The Internet connection appears to be offline."))
    }

    /// Review (2026-10-02): the reset judged reachability on failure reports that can be STALE. A failure
    /// an earlier sync recorded, which a fresh sync no longer sees, must not block the reset.
    func testAnEarlierFailureThatAFreshSyncClearsDoesNotBlockTheReset() async throws {
        let s = try await store()
        let offline = AccountSyncFailure(accountId: a, email: "a@x.com", message: "offline")
        let c = MailboxCoordinator(store: s, sync: CursorWritingSync(store: s, account: b, gated: false,
                                                                     failures: [[offline], [], []]))
        await c.start()
        await c.syncNow(reconcilingLabels: false)   // records the failure

        let outcome = await c.resetLocalCopy(accountId: a)

        XCTAssertEqual(outcome, .reset, "a failure the connection has since recovered from blocked the reset")
    }

    /// And the other way: a connection lost since the last sync must refuse, not empty the account.
    func testAFailureOnTheResetsOwnFreshSyncRefuses() async throws {
        let s = try await store()
        let offline = AccountSyncFailure(accountId: a, email: "a@x.com", message: "offline")
        let c = MailboxCoordinator(store: s, sync: CursorWritingSync(store: s, account: b, gated: false,
                                                                     failures: [[], [offline]]))
        await c.start()
        await c.syncNow(reconcilingLabels: false)   // clean

        let outcome = await c.resetLocalCopy(accountId: a)

        XCTAssertEqual(outcome, .cannotReachGmail("offline"))
        let mail = try await s.messages(inThread: "t", accountId: a)
        XCTAssertFalse(mail.isEmpty, "an account that had just lost the connection was emptied")
    }

    func testUnsentChangesRefuseAndLeaveEverythingAlone() async throws {
        let s = try await store()
        try await s.enqueueMutation(PendingMutation(id: "pm", messageId: "m", addLabelIDs: ["STARRED"],
                                                    removeLabelIDs: [], createdAt: Date(), accountId: a))
        let c = MailboxCoordinator(store: s)
        await c.start()
        await c.select(.thread(account: a, id: "t"))

        let outcome = await c.resetLocalCopy(accountId: a)

        XCTAssertEqual(outcome, .unsentChanges(1))
        XCTAssertEqual(c.selectedTargets, [.thread(account: a, id: "t")])
        let mail = try await s.messages(inThread: "t", accountId: a)
        XCTAssertFalse(mail.isEmpty)
        XCTAssertTrue(outcome.message.contains("1 change hasn't reached Gmail"))
    }

    /// Gmail can be reached again, so the queued change goes out on the reset's own sync and the
    /// reset proceeds (review 1-sync-store #1). Before, nothing but a triage action sent the queue, so
    /// "Try again once they have" asked the user to wait for something that would never happen.
    private struct DrainingFlush: MutationFlushing {
        let store: MailStore
        func flush() async -> FlushOutcome {
            for m in (try? await store.pendingMutations(accountId: Account.migratedID)) ?? [] {
                try? await store.deleteMutation(id: m.id)
            }
            return FlushOutcome()
        }
    }

    func testUnsentChangesTheResetsSyncCanSendDoNotRefuse() async throws {
        let s = try await store()
        try await s.enqueueMutation(PendingMutation(id: "pm", messageId: "m", addLabelIDs: ["STARRED"],
                                                    removeLabelIDs: [], createdAt: Date(), accountId: a))
        let c = MailboxCoordinator(store: s, flush: DrainingFlush(store: s))
        await c.start()

        let outcome = await c.resetLocalCopy(accountId: a)

        XCTAssertEqual(outcome, .reset, "the queued change was never sent, so the reset refused")
    }

    // MARK: Settings

    func testSettingsSaysWhatHappenedAndRunsOneAtATime() async throws {
        let s = try await store()
        let m = AccountsSettingsModel(store: s, accounts: NoAccountManagement())
        await m.load()
        var asked: [String] = []
        m.resetLocalCopy = { id in asked.append(id); return .reset }

        await m.resetLocalCopy(id: b)

        XCTAssertEqual(asked, [b])
        XCTAssertEqual(m.resetNotice, LocalCopyResetOutcome.reset.message)
        XCTAssertNil(m.resettingLocalCopy)
        XCTAssertTrue(m.resetConfirmationMessage(for: b).contains("b@x.com"))
    }
}
