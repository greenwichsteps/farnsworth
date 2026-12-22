import XCTest
import GRDB
import CryptoKit
import Synchronization
@testable import FarnsworthUI
import MailStore

/// Fix round 2026-12-20 for the signed queue (founder: fail visible, never silent): what the user
/// sees when a queued send or change fails the check.
@MainActor
final class SignedQueueUITests: XCTestCase {
    final class Outbox: Outboxing, @unchecked Sendable {
        var stored: [OutboxUIEntry]
        var discarded: [String] = []
        var discardRefused = false
        var opening: OutboxDraftOpening = .ready(messageID: "DM", accountId: Account.migratedID)
        init(_ e: [OutboxUIEntry]) { stored = e }
        func enqueue(to: String, cc: String, bcc: String, subject: String, text: String?, html: String?, attachments: [ComposeAttachment], inReplyTo: String?, references: [String], threadId: String?, sendAfter: Date?, from: String?, accountId: String) async throws -> String { "" }
        func enqueueExistingDraft(draftId: String, threadId: String?, toSummary: String, subject: String, sendAfter: Date?, accountId: String) async throws -> String { "" }
        func flush() async -> [AccountSyncFailure] { [] }
        func flushIgnoringHolds() async -> [AccountSyncFailure] { [] }
        func undo(id: String) async -> Bool { false }
        func retry(id: String) async {}
        func cancel(id: String) async {}
        func prepareDraft(id: String) async -> OutboxDraftOpening { opening }
        func discard(id: String) async -> Bool {
            guard !discardRefused else { return false }
            discarded.append(id); stored.removeAll { $0.id == id }
            return true
        }
        func entries(accounts: Set<String>) async -> [OutboxUIEntry] { stored }
    }

    private let waiting = OutboxUIEntry(id: "1", to: "a@b.example", subject: "Hi", status: "queued", error: nil,
                                        needsYourOK: true)

    /// Open Draft opens the draft in compose (as Gmail has it) and takes the row out; nothing is sent
    /// from the row itself (security review of the fix round, 1).
    func testOpenDraftOpensComposeAndTakesTheRowOut() async {
        let ob = Outbox([waiting])
        let m = OutboxModel(outbox: ob)
        await m.load(accounts: [Account.migratedID])
        var opened: [String] = []
        await m.openDraft(id: "1", accounts: [Account.migratedID]) { id, _ in opened.append(id) }
        XCTAssertEqual(opened, ["DM"])
        XCTAssertEqual(ob.discarded, ["1"])
        XCTAssertTrue(m.entries.isEmpty)
    }

    /// A draft Gmail no longer has: compose does not open, the row stays and offers only Discard.
    func testAGoneDraftLeavesOnlyDiscard() async {
        let ob = Outbox([waiting])
        ob.opening = .gone
        let m = OutboxModel(outbox: ob)
        await m.load(accounts: [Account.migratedID])
        var opened = 0
        await m.openDraft(id: "1", accounts: [Account.migratedID]) { _, _ in opened += 1 }
        XCTAssertEqual(opened, 0)
        XCTAssertEqual(m.goneDrafts, ["1"])
        XCTAssertEqual(m.entries.map(\.id), ["1"])
        await m.discard(id: "1", accounts: [Account.migratedID])
        XCTAssertEqual(ob.discarded, ["1"])
        XCTAssertTrue(m.entries.isEmpty)
    }

    /// Offline: nothing opens, nothing goes, and the pane says so.
    func testAnUnreachableGmailIsSaid() async {
        let ob = Outbox([waiting])
        ob.opening = .unavailable
        let m = OutboxModel(outbox: ob)
        await m.load(accounts: [Account.migratedID])
        await m.openDraft(id: "1", accounts: [Account.migratedID]) { _, _ in XCTFail("compose opened") }
        XCTAssertEqual(m.notice, OutboxModel.draftUnavailable)
        XCTAssertTrue(ob.discarded.isEmpty)
    }

    /// Security review 2026-12-21, 2: a Discard the store could not make final (the ledger out of
    /// reach) leaves the row, and the pane says so instead of looking done.
    func testADiscardThatDidNotTakeIsSaid() async {
        let ob = Outbox([waiting])
        ob.discardRefused = true
        let m = OutboxModel(outbox: ob)
        await m.load(accounts: [Account.migratedID])
        await m.discard(id: "1", accounts: [Account.migratedID])
        XCTAssertEqual(m.entries.map(\.id), ["1"])
        XCTAssertEqual(m.notice, OutboxModel.discardNotFinal)
        XCTAssertFalse(OutboxModel.discardNotFinal.contains("\u{2014}"))
    }

    /// Third review, 3: Open Draft opens compose only once the row is out of the Outbox. A refused
    /// discard would leave the row queued while the user sends the draft from compose: two sends.
    func testOpenDraftWithARefusedDiscardOpensNoCompose() async {
        let ob = Outbox([waiting])
        ob.discardRefused = true
        let m = OutboxModel(outbox: ob)
        await m.load(accounts: [Account.migratedID])
        await m.openDraft(id: "1", accounts: [Account.migratedID]) { _, _ in XCTFail("compose opened") }
        XCTAssertEqual(m.entries.map(\.id), ["1"])
        XCTAssertEqual(m.notice, OutboxModel.discardNotFinal)
    }

    func testTheAnotherCopyLineSaysWhatToDo() {
        let line = MailboxCoordinator.queueNoticeLine(.anotherCopyOpen)
        XCTAssertTrue(line.contains("Another copy of Farnsworth is open"))
        XCTAssertFalse(line.contains("\u{2014}"))
    }

    /// The state's name, and what Discard does, said where Discard is confirmed (as Cancel is).
    func testTheWordsTheOutboxUses() {
        XCTAssertEqual(OutboxModel.needsYourOK, "Needs your OK")
        XCTAssertTrue(OutboxModel.discardConfirmationMessage.contains("Drafts"))
        XCTAssertFalse(OutboxModel.discardConfirmationTitle.isEmpty)
    }

    /// A refused change: the status bar says so once, after the flush that found it.
    func testARefusedChangeIsSaidOnceOnTheStatusLine() async throws {
        final class Reading: MutationFlushing, @unchecked Sendable {
            let store: MailStore
            init(_ s: MailStore) { store = s }
            func flush() async -> FlushOutcome { _ = try? await store.pendingMutations(); return FlushOutcome() }
        }
        let q = try DatabaseQueue()
        let store = try MailStore(q)
        try await store.upsertThreads([Thread(id: "T1")])
        try await store.upsertMessages([Message(id: "M1", threadId: "T1")])
        try await q.write { db in
            try db.execute(sql: """
                INSERT INTO pending_mutation (id, accountId, messageId, addLabels, removeLabels, attempts, createdAt, operation)
                VALUES ('evil', ?, 'M1', 'TRASH', 'INBOX', 0, ?, 'trash')
                """, arguments: [Account.migratedID, Date()])
        }
        let c = MailboxCoordinator(store: store, flush: Reading(store), statusDuration: .seconds(30))
        await c.syncNow(reconcilingLabels: false)
        XCTAssertEqual(c.statusMessage, "1 change made earlier was not sent to Gmail.")
        XCTAssertEqual(MailboxCoordinator.queueNoticeLine(.changesNotSent(3)), "3 changes made earlier were not sent to Gmail.")
        XCTAssertTrue(MailboxCoordinator.queueNoticeLine(.protectionUnreadable).contains("wait"))
    }

    /// A bulk archive through the mailbox is one action for the queue's ledger: a handful of keychain
    /// writes, not one per message (fix round M3).
    func testABulkArchiveWritesTheLedgerAFewTimes() async throws {
        final class Counting: QueueLedgerStore, @unchecked Sendable {
            private let s = Mutex<(rows: [String: QueueLedgerRow]?, generation: Int, saves: Int)>((nil, 0, 0))
            var saves: Int { s.withLock { $0.saves } }
            func load() -> QueueLedgerLoad {
                s.withLock { s in s.rows.map { .rows($0, generation: s.generation) } ?? .absent }
            }
            func save(_ rows: [String: QueueLedgerRow], generation: Int) -> Bool {
                s.withLock { $0 = (rows, generation, $0.saves + 1) }; return true
            }
        }
        let ledger = Counting()
        let store = try MailStore(DatabaseQueue(), queue: QueueProtection(key: SymmetricKey(size: .bits256),
                                                                          ledger: ledger, mode: .protected))
        try await store.upsertLabels([Label(id: "INBOX", name: "Inbox", type: "system")])
        let threads = (0..<300).map { Thread(id: "T\($0)") }
        try await store.upsertThreads(threads)
        let messages = threads.flatMap { t in (0..<3).map { Message(id: "\(t.id)-\($0)", threadId: t.id) } }
        try await store.upsertMessages(messages)
        try await store.upsertMessageLabels(messages.map { MessageLabel(messageId: $0.id, labelId: "INBOX") })
        let c = MailboxCoordinator(store: store)
        let before = ledger.saves
        await c.archive(threads.map { MailTarget.thread(account: Account.migratedID, id: $0.id) })
        let queued = try await store.pendingMutations()
        XCTAssertEqual(queued.count, 900, "the fixture must queue a change per message")
        XCTAssertLessThanOrEqual(ledger.saves - before, 6, "one keychain write per message would be 900")
    }
}
