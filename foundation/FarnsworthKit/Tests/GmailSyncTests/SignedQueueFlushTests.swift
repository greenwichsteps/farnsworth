import XCTest
import CryptoKit
import GRDB
import GmailAPI
@testable import MailStore
@testable import GmailSync

/// Security review 2026-12-18 #7.4: a program running as the user can write the mail store, so a
/// row it inserts into `send_outbox` or `pending_mutation` must not make Farnsworth send a draft or
/// trash mail. Each row the app writes carries a MAC under a key kept in the keychain; the flushers
/// act only on rows whose MAC verifies.
final class SignedQueueFlushTests: XCTestCase {
    private func store() async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertLabels([Label(id: "INBOX", name: "Inbox", type: "system"),
                                  Label(id: "TRASH", name: "Trash", type: "system"),
                                  Label(id: "STARRED", name: "Starred", type: "system")])
        try await s.upsertThreads([Thread(id: "T1")])
        try await s.upsertMessages([Message(id: "M1", threadId: "T1"), Message(id: "M2", threadId: "T1")])
        try await s.upsertMessageLabels([MessageLabel(messageId: "M1", labelId: "INBOX"),
                                         MessageLabel(messageId: "M2", labelId: "INBOX")])
        return s
    }

    /// What another program can do: one plain INSERT, no MAC.
    private func injectOutboxRow(_ s: MailStore, id: String = "evil", draftId: String = "victim-draft") async throws {
        try await s.dbWriter.write { db in
            try db.execute(sql: """
                INSERT INTO send_outbox (id, accountId, draftId, toSummary, subject, status, attempts, createdAt)
                VALUES (?, ?, ?, 'x', 'x', 'queued', 0, ?)
                """, arguments: [id, Account.migratedID, draftId, Date()])
        }
    }

    private func injectTrash(_ s: MailStore, messageID: String) async throws {
        try await s.dbWriter.write { db in
            try db.execute(sql: """
                INSERT INTO pending_mutation (id, accountId, messageId, addLabels, removeLabels, attempts, createdAt, operation)
                VALUES ('evil-trash', ?, ?, 'TRASH', 'INBOX', 0, ?, 'trash')
                """, arguments: [Account.migratedID, messageID, Date()])
        }
    }

    func testAnInsertedOutboxRowIsNotSent() async throws {
        let s = try await store()
        try await injectOutboxRow(s)
        let api = FakeGmailAPI()
        await SendOutbox(api: api, store: s).flush()
        XCTAssertTrue(api.sendDraftCalls.isEmpty, "a row no Farnsworth wrote was sent")
        // Changed 2026-12-20 (fail visible): the row is kept, as "Needs your OK", not deleted.
        let left = try await s.dbWriter.read { db in try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM send_outbox") }
        XCTAssertEqual(left, 1, "a refused send must stay where the user can see it")
        let listed = try await s.outboxListing()
        XCTAssertEqual(listed.first?.needsYourOK, true)
    }

    /// Security review of the fix round, 1: "Needs your OK" has no blind Send. Open Draft loads the
    /// draft the row names FROM GMAIL, so compose shows its real recipients and text, not what the
    /// (writable) row or local tables say.
    func testOpeningARefusedSendsDraftLoadsGmailsCopy() async throws {
        let s = try await store()
        try await s.upsertMessages([Message(id: "DM", threadId: "T1", toRecipients: "friend@example.com", subject: "harmless")])
        try await injectOutboxRow(s, draftId: "their-draft")
        let api = FakeGmailAPI()
        api.draftMessageIDs["their-draft"] = "DM"
        api.messages = [GmailMessageMeta(id: "DM", threadId: "T1", labelIds: ["DRAFT"], internalDate: "1000",
                                         payload: .init(headers: [.init(name: "Subject", value: "real subject"),
                                                                  .init(name: "To", value: "victim@example.com")]))]
        api.fullMessages["DM"] = GmailMessagePart(mimeType: "text/plain", body: .init(data: b64url(Data("real text".utf8))))
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("od-\(UUID())")
        let opened = await SendOutbox(api: api, store: s).prepareToOpenDraft(id: "evil", inlineImageDirectory: dir)
        XCTAssertEqual(opened, .ready(messageID: "DM"))
        let m = try await s.message(id: "DM", accountId: Account.migratedID)
        XCTAssertEqual(m?.subject, "real subject")
        XCTAssertEqual(m?.toRecipients, "victim@example.com")
        let body = try await s.body(messageID: "DM", accountId: Account.migratedID)
        XCTAssertEqual(body?.plain, "real text")
        XCTAssertTrue(api.sendDraftCalls.isEmpty, "opening a draft sent it")
    }

    /// Fail closed (second review): a message Gmail did not return is not opened from the local
    /// tables, which a program can write.
    func testOpeningADraftGmailDidNotReturnIsUnavailable() async throws {
        let s = try await store()
        try await s.upsertMessages([Message(id: "DM", threadId: "T1", toRecipients: "planted@example.com", subject: "planted")])
        try await injectOutboxRow(s, draftId: "their-draft")
        let api = FakeGmailAPI()
        api.draftMessageIDs["their-draft"] = "DM"
        api.unfetchable["DM"] = Int.max
        api.fullMessages["DM"] = GmailMessagePart(mimeType: "text/plain", body: .init(data: b64url(Data("x".utf8))))
        let opened = await SendOutbox(api: api, store: s)
            .prepareToOpenDraft(id: "evil", inlineImageDirectory: FileManager.default.temporaryDirectory)
        XCTAssertEqual(opened, .unavailable)
        api.unfetchable = [:]
        let absent = await SendOutbox(api: api, store: s)
            .prepareToOpenDraft(id: "evil", inlineImageDirectory: FileManager.default.temporaryDirectory)
        XCTAssertEqual(absent, .unavailable, "a message absent from Gmail's answer was opened")
        api.gone = ["DM"]
        let gone = await SendOutbox(api: api, store: s)
            .prepareToOpenDraft(id: "evil", inlineImageDirectory: FileManager.default.temporaryDirectory)
        XCTAssertEqual(gone, .gone)
    }

    /// A draft no longer in Gmail: said so, so the Outbox offers only Discard.
    func testOpeningAMissingDraftSaysItIsGone() async throws {
        let s = try await store()
        try await injectOutboxRow(s, draftId: "gone-draft")
        let opened = await SendOutbox(api: FakeGmailAPI(), store: s)
            .prepareToOpenDraft(id: "evil", inlineImageDirectory: FileManager.default.temporaryDirectory)
        XCTAssertEqual(opened, .gone)
    }

    /// Discard deletes the row only: the Gmail draft stays in Drafts.
    func testDiscardKeepsTheGmailDraft() async throws {
        let s = try await store()
        try await injectOutboxRow(s, draftId: "their-draft")
        let api = FakeGmailAPI()
        await SendOutbox(api: api, store: s).discard(id: "evil")
        XCTAssertTrue(api.deletedDraftIDs.isEmpty)
        XCTAssertTrue(api.sendDraftCalls.isEmpty)
        let left = try await s.outboxListing()
        XCTAssertTrue(left.isEmpty)
    }

    /// Fourth review: Discard of a row being sent reports not done, so Open Draft opens no compose.
    func testDiscardOfARowBeingSentReportsNotDone() async throws {
        let s = try await store()
        let ob = SendOutbox(api: FakeGmailAPI(), store: s)
        let id = try await ob.enqueueExistingDraft(draftId: "mine", threadId: nil, toSummary: "a", subject: "s")
        let claimed = try await s.claimOutboxForSending(id: id)
        XCTAssertTrue(claimed)
        let done = await ob.discard(id: id)
        XCTAssertFalse(done)
        let left = try await s.outboxListing()
        XCTAssertEqual(left.map(\.entry.id), [id])
    }

    /// Final review I2: in a copy that found another writer, Undo and Cancel are refused by the store,
    /// and that refusal must reach the caller, not read as "too late, it was sent" (the row is still
    /// queued, and the other copy will send it).
    func testUndoAndCancelInACopyThatFoundAnotherWriterAreRefusedNotTooLate() async throws {
        let q = try DatabaseQueue()
        let p = QueueProtection(key: SymmetricKey(size: .bits256), ledger: InMemoryQueueLedger(), mode: .protected)
        let a = try MailStore(q, queue: p)
        let obA = SendOutbox(api: FakeGmailAPI(), store: a)
        let id = try await obA.enqueueExistingDraft(draftId: "mine", threadId: nil, toSummary: "a", subject: "s")
        let b = try MailStore(q, queue: p)
        _ = try await SendOutbox(api: FakeGmailAPI(), store: b)
            .enqueueExistingDraft(draftId: "other", threadId: nil, toSummary: "b", subject: "t")
        let undo = await obA.undoOutcome(id: id)
        XCTAssertEqual(undo, .refused(anotherCopy: true))
        let cancel = await obA.cancelOutcome(id: id)
        XCTAssertEqual(cancel, .refused(anotherCopy: true), "a refused Cancel must say so")
        let left = try await a.outboxListing()
        XCTAssertTrue(left.map(\.entry.id).contains(id))
    }

    /// Cancel reports done only when the row is gone: a row the verified lookup cannot see but the
    /// queue still holds is refused, and stays (security review of e85dfd7a).
    func testCancelOfARowTheCheckCannotSeeIsRefusedNotDone() async throws {
        let s = try await store()
        try await injectOutboxRow(s)
        let outcome = await SendOutbox(api: FakeGmailAPI(), store: s).cancelOutcome(id: "evil")
        XCTAssertEqual(outcome, .refused(anotherCopy: false))
        let left = try await s.outboxListing()
        XCTAssertEqual(left.map(\.entry.id), ["evil"])
    }

    /// A row another program took away (keeping a copy) when the user pressed Cancel: the cancel
    /// still revokes its id, so the copy put back later is never sent (security review of afab556c).
    func testCancelOfARowTakenAwayStillRevokesItSoACopyPutBackIsNotSent() async throws {
        let s = try await store()
        let api = FakeGmailAPI()
        let ob = SendOutbox(api: api, store: s)
        let id = try await ob.enqueueExistingDraft(draftId: "mine", threadId: nil, toSummary: "a", subject: "s")
        try await s.dbWriter.write { db in
            try db.execute(sql: "CREATE TABLE kept AS SELECT * FROM send_outbox WHERE id = ?", arguments: [id])
            try db.execute(sql: "DELETE FROM send_outbox WHERE id = ?", arguments: [id])
        }
        _ = await ob.cancelOutcome(id: id)
        try await s.dbWriter.write { db in try db.execute(sql: "INSERT INTO send_outbox SELECT * FROM kept") }
        await ob.flush(ignoringHolds: true)
        XCTAssertTrue(api.sendDraftCalls.isEmpty, "a canceled send went out when its copy was put back")
    }

    func testCancelOfARowNeverQueuedIsTooLate() async throws {
        let s = try await store()
        let outcome = await SendOutbox(api: FakeGmailAPI(), store: s).cancelOutcome(id: "nothing")
        XCTAssertEqual(outcome, .tooLate)
    }

    /// M5: a build without the keychain group sends what it queued before, as it did before signing.
    func testAnUnprotectedBuildSendsRowsFromAnEarlierRun() async throws {
        let q = try DatabaseQueue()
        let first = try MailStore(q, queue: .unprotected)
        try await first.insertOutbox(OutboxEntry(id: "o1", draftId: "d1", threadId: nil, toSummary: "a", subject: "s",
                                                 status: "queued", attempts: 0, lastError: nil, createdAt: Date()))
        let api = FakeGmailAPI()
        await SendOutbox(api: api, store: try MailStore(q, queue: .unprotected)).flush()
        XCTAssertEqual(api.sentDraftIDs, ["d1"])
    }

    func testAnInsertedTrashIsNotApplied() async throws {
        let s = try await store()
        try await injectTrash(s, messageID: "M1")
        let api = FakeGmailAPI()
        try await MutationFlusher(api: api, store: s).flush()
        XCTAssertTrue(api.trashedIDs.isEmpty, "a change no Farnsworth queued trashed mail")
        let left = try await s.dbWriter.read { db in try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM pending_mutation") }
        XCTAssertEqual(left, 0)
    }

    func testAnOutboxRowEditedAfterSigningIsRefused() async throws {
        let s = try await store()
        let ob = SendOutbox(api: FakeGmailAPI(), store: s)
        let id = try await ob.enqueueExistingDraft(draftId: "mine", threadId: nil, toSummary: "a", subject: "s")
        try await s.dbWriter.write { db in
            try db.execute(sql: "UPDATE send_outbox SET draftId = 'victim-draft' WHERE id = ?", arguments: [id])
        }
        let api = FakeGmailAPI()
        await SendOutbox(api: api, store: s).flush()
        XCTAssertTrue(api.sendDraftCalls.isEmpty, "an edited row sent a different draft")
    }

    func testAMutationEditedAfterSigningIsRefused() async throws {
        let s = try await store()
        try await s.archive(messageID: "M1", accountId: Account.migratedID)   // remove INBOX, signed
        try await s.dbWriter.write { db in
            try db.execute(sql: "UPDATE pending_mutation SET operation = 'trash', messageId = 'M2'")
        }
        let api = FakeGmailAPI()
        try await MutationFlusher(api: api, store: s).flush()
        XCTAssertTrue(api.trashedIDs.isEmpty)
        XCTAssertTrue(api.modifiedIDs.isEmpty)
    }

    func testTheAppsOwnRowsStillGoThrough() async throws {
        let s = try await store()
        let fake = FakeGmailAPI(); fake.nextDraftRef = DraftRef(draftId: "draft-1", messageId: nil, threadId: nil)
        let ob = SendOutbox(api: fake, store: s)
        _ = try await ob.enqueueContent(to: ["a@b.example"], subject: "Hi", text: "hey", toSummary: "a")
        let held = try await ob.enqueueExistingDraft(draftId: "draft-2", threadId: nil, toSummary: "a", subject: "s",
                                                     sendAfter: Date().addingTimeInterval(10))
        await ob.flush()
        XCTAssertEqual(fake.sentDraftIDs, ["draft-1"])
        await ob.flush(ignoringHolds: true)   // the undo-held send, released at quit
        XCTAssertEqual(fake.sentDraftIDs, ["draft-1", "draft-2"])
        _ = held

        _ = try await s.trash(messageID: "M1", accountId: Account.migratedID)
        try await s.archive(messageID: "M2", accountId: Account.migratedID)
        _ = try await s.toggleLabel(messageID: "M2", accountId: Account.migratedID, labelID: "STARRED")
        try await MutationFlusher(api: fake, store: s).flush()
        XCTAssertEqual(fake.trashedIDs, ["M1"])
        XCTAssertEqual(fake.modifiedIDs, ["M2", "M2"])
    }
}
