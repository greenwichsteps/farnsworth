import XCTest
@testable import GmailSync
import GmailAPI
import MailStore

/// The queue and the credentials must agree (GRE-205).
///
/// Both flushers used to read EVERY account's queued work and send it through ONE account's Gmail.
/// That is the most destructive shape in the app: an archive performed in mailbox B applied to
/// mailbox A, or a message composed in B sent from A — on the wire, where the recipient sees it and
/// the sender does not.
final class PerAccountFlushTests: XCTestCase {
    /// Two accounts, one message each, DISTINCT ids so nothing here depends on the collision case.
    private func twoAccountStore() async throws -> MailStore {
        let store = try MailStore()
        try await store.upsertAccount(Account(id: "second", email: "b@example.com", sortIndex: 1))
        for (account, mid) in [(Account.migratedID, "m-a"), ("second", "m-b")] {
            try await store.upsertThreads([Thread(id: "t-\(account)", accountId: account)])
            try await store.upsertMessages([Message(id: mid, threadId: "t-\(account)", accountId: account)])
            try await store.upsertLabels([
                Label(id: "INBOX", name: "Inbox", type: "system", accountId: account),
                Label(id: "STARRED", name: "Starred", type: "system", accountId: account)])
            _ = try await store.applyLabelChange(messageID: mid, accountId: account, add: ["STARRED"], remove: [])
        }
        return store
    }

    func testAQueueBelongsToItsAccount() async throws {
        let store = try await twoAccountStore()
        let first = try await store.pendingMutations()
        let second = try await store.pendingMutations(accountId: "second")
        XCTAssertEqual(first.map(\.messageId), ["m-a"])
        XCTAssertEqual(second.map(\.messageId), ["m-b"], "one account's queue contained the other's work")
    }

    /// **The one that acts on the wrong mailbox.** Flushing the second account must send only the
    /// second account's changes — unscoped, it sent the first account's too, through the second
    /// account's credentials.
    func testFlushingOneAccountOnlySendsThatAccountsChanges() async throws {
        let store = try await twoAccountStore()
        let api = FakeGmailAPI()

        _ = try await MutationFlusher(api: api, store: store, accountId: "second").flush()

        XCTAssertEqual(api.modifiedIDs, ["m-b"],
                       "the flush reached into another account's queue and acted on its mail")
    }

    /// And the first account's work is still there afterwards, rather than having been drained by
    /// somebody else's flush.
    func testAnotherAccountsQueueSurvivesAFlush() async throws {
        let store = try await twoAccountStore()
        _ = try await MutationFlusher(api: FakeGmailAPI(), store: store, accountId: "second").flush()

        let first = try await store.pendingMutations()
        XCTAssertEqual(first.map(\.messageId), ["m-a"],
                       "one account's flush consumed the other account's queued work")
    }

    /// **All four writes, because the first two versions of this test proved less than its name.**
    /// v1 never constructed a `BodyFetcher` at all — it called `store.setBody` directly, testing code
    /// that shipped with the account migration. v2 built one but fed it a single `text/html` part, so
    /// `upsertAttachment`, `upsertInlineImage` and the `hasAttachments` re-upsert never ran: reverting
    /// those two stamps to `Account.migratedID` left 212 GmailSync tests green. A multipart fixture is
    /// what makes the name true.
    ///
    /// Every row here is keyed by (account, id), so unstamped they land under the migrated account: a
    /// foreign-key violation for a second account's mail, swallowed by `LiveBodyFetch`'s best-effort
    /// `try?` into a permanently blank reading pane, or a silent overwrite of the first account's
    /// cached body on a colliding id.
    func testEverythingABodyFetchWritesIsFiledUnderItsOwnAccount() async throws {
        let store = try await twoAccountStore()
        let api = FakeGmailAPI()
        func b64url(_ d: Data) -> String { d.base64URLEncodedString() }
        api.fullMessages["m-b"] = GmailMessagePart(mimeType: "multipart/related", parts: [
            GmailMessagePart(partId: "1", mimeType: "text/html", filename: nil,
                             headers: [.init(name: "Subject", value: "B")],
                             body: .init(attachmentId: nil, size: 30,
                                         data: b64url(Data("<p>b</p><img src=\"cid:logo\">".utf8)))),
            GmailMessagePart(partId: "2", mimeType: "image/png", filename: "logo.png",
                             headers: [.init(name: "Content-ID", value: "<logo>")],
                             body: .init(attachmentId: nil, size: 7, data: b64url(Data("PNGDATA".utf8)))),
            GmailMessagePart(partId: "3", mimeType: "application/pdf", filename: "f.pdf",
                             headers: [], body: .init(attachmentId: "att-b", size: 42, data: nil)),
        ])
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }

        try await BodyFetcher(api: api, store: store, inlineImageDirectory: dir, accountId: "second")
            .fetchBody(messageID: "m-b")

        let body = try await store.body(messageID: "m-b", accountId: "second")
        XCTAssertNotNil(body, "the fetch wrote nothing at all")
        XCTAssertEqual(body?.accountId, "second", "the body was filed under the wrong account")

        // Two of them: a part with a filename is an attachment even when it is also the inline
        // image, which is `ReceivedMIME`'s real behaviour rather than something to work around.
        let attachments = try await store.attachments(forMessage: "m-b", accountId: "second")
        XCTAssertFalse(attachments.isEmpty, "no attachment row was written at all")
        XCTAssertEqual(Set(attachments.map(\.accountId)), ["second"],
                       "an attachment was filed under the wrong account")

        let images = try await store.inlineImages(forMessage: "m-b", accountId: "second")
        XCTAssertEqual(images.values.map(\.accountId), ["second"],
                       "the inline image was filed under the wrong account")

        // The `hasAttachments` re-upsert is the fourth write, and it reads the message back through
        // an account-scoped lookup — so it only lands if THAT is scoped too.
        let message = try await store.message(id: "m-b", accountId: "second")
        XCTAssertEqual(message?.hasAttachments, true,
                       "the attachment flag was written to the other account's row, or not at all")
    }

    // `testTheStoreCanSayWhichAccountHoldsAMessage` pinned `MailStore.accountId(forMessage:)`, the
    // lowest-account guess: deleted along with it in GRE-205 Task 8, since every caller now has its
    // account in hand instead of asking the store to guess. There is no scoped replacement to pin;
    // the property this test protected (a caller cannot silently ask the wrong mailbox) is now the
    // WHOLE suite's job, not one method's.

    /// **A queued send must be stamped with the account that composed it.** `send_outbox.accountId`
    /// is NOT NULL with a DEFAULT and no foreign key, so an unstamped row inserts silently under the
    /// migrated account — where this sender's own scoped flush never sees it and the MIGRATED
    /// sender's does. That sends a message composed in one mailbox through another's credentials:
    /// the very bug this type was scoped to prevent, through a different door.
    func testAQueuedSendIsStampedWithTheAccountThatComposedIt() async throws {
        let store = try await twoAccountStore()
        let sender = SendOutbox(api: FakeGmailAPI(), store: store, accountId: "second")

        let id = try await sender.enqueueExistingDraft(draftId: "d-b", threadId: nil,
                                                       toSummary: "x@y.z", subject: "B")

        let underSecond = try await store.outboxEntries(accountId: "second")
        XCTAssertEqual(underSecond.map(\.id), [id],
                       "the second account's queued send was filed under the first")
        let underFirst = try await store.outboxEntries()
        XCTAssertTrue(underFirst.isEmpty, "it landed in the migrated account's queue as well")
    }

    /// The outbox has the same shape and a worse consequence: the recipient sees which account sent
    /// it, and the sender does not.
    func testTheOutboxQueueBelongsToItsAccount() async throws {
        let store = try MailStore()
        try await store.upsertAccount(Account(id: "second", email: "b@example.com", sortIndex: 1))
        try await store.insertOutbox(OutboxEntry(id: "o-a", draftId: "d-a", threadId: nil,
                                                 toSummary: "x@y.z", subject: "A", status: "queued",
                                                 attempts: 0, lastError: nil, createdAt: Date()))
        try await store.insertOutbox(OutboxEntry(id: "o-b", draftId: "d-b", threadId: nil,
                                                 toSummary: "x@y.z", subject: "B", status: "queued",
                                                 attempts: 0, lastError: nil, createdAt: Date(),
                                                 accountId: "second"))

        let first = try await store.outboxEntries()
        let second = try await store.outboxEntries(accountId: "second")
        XCTAssertEqual(first.map(\.id), ["o-a"])
        XCTAssertEqual(second.map(\.id), ["o-b"], "one account's outbox contained the other's mail")
    }
}
