import XCTest
import GRDB
@testable import GmailSync
import Compose
@testable import GmailAPI
@testable import MailStore

final class ComposerDraftTests: XCTestCase {
    func testUpdateDraftCallsAPIAndUpsertsLocal() async throws {
        let api = FakeGmailAPI()
        let store = try MailStore()
        let c = Composer(api: api, store: store)
        let ref = try await c.updateDraft(id: "d1", to: ["x@y.com"], cc: [], bcc: [], subject: "S",
                                          text: "b", html: nil, attachments: [], threadId: "t1")
        XCTAssertEqual(ref.draftId, "d1")
        XCTAssertEqual(api.updatedDraftIDs, ["d1"])
        let local = try await store.draft(id: "d1")
        XCTAssertEqual(local?.id, "d1")
    }

    /// GRE-578 review M5: no committed state may hold the new draft message without its DRAFT label,
    /// or the Spotlight indexer, reading between the two writes, indexes a draft.
    func testADraftMessageIsNeverCommittedWithoutItsDraftLabel() async throws {
        let store = try MailStore()
        let watcher = UnlabelledDraftWatcher()
        store.dbWriter.add(transactionObserver: watcher, extent: .observerLifetime)
        _ = try await Composer(api: FakeGmailAPI(), store: store, accountId: Account.migratedID)
            .saveDraft(to: ["x@y.com"], subject: "S", text: "b")
        let total = try await store.dbWriter.read { db in try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM message") ?? 0 }
        XCTAssertEqual(total, 1, "the fixture must actually write the draft message")
        XCTAssertEqual(watcher.worst, 0, "a commit left a message with no DRAFT label")
    }

    /// GRE-512 Task 5: a new message, reply or forward that already has an autosaved draft is sent AS
    /// that draft (`drafts.send`), after one last `updateDraft`. For that to be the same send as the
    /// create-and-send it replaced, the update must put the same bytes on the wire as
    /// `SendOutbox.enqueueContent` does for the same fields: threading headers, From alias,
    /// attachments and all. Same boundary, so the two raws compare byte for byte.
    func testAPreSendUpdateWritesTheSameMessageAsACreateAndSend() async throws {
        let builder = MIMEBuilder(boundaryProvider: { "fixed-boundary" })
        let attachment = OutgoingAttachment(filename: "a.txt", mimeType: "text/plain", data: Data("hi".utf8))
        let composerAPI = FakeGmailAPI()
        _ = try await Composer(api: composerAPI, store: try MailStore(), accountId: "second", builder: builder)
            .updateDraft(id: "d1", to: ["\"Doe, Jane\" <jane@x.com>"], cc: ["c@x.com"], bcc: [], subject: "Re: Hi",
                         text: "typed", html: "<p>typed</p>", attachments: [attachment], threadId: "T",
                         from: "Alias <alias@x.com>", inReplyTo: "<M@x>", references: ["<R@x>", "<M@x>"])
        let outboxAPI = FakeGmailAPI()
        _ = try await SendOutbox(api: outboxAPI, store: try MailStore(), builder: builder, accountId: "second")
            .enqueueContent(to: ["\"Doe, Jane\" <jane@x.com>"], cc: ["c@x.com"], bcc: [], subject: "Re: Hi",
                            text: "typed", html: "<p>typed</p>", attachments: [attachment],
                            inReplyTo: "<M@x>", references: ["<R@x>", "<M@x>"], threadId: "T",
                            toSummary: "Jane", from: "Alias <alias@x.com>")

        let updated = try XCTUnwrap(composerAPI.updatedDrafts.first)
        let created = try XCTUnwrap(outboxAPI.createdDrafts.first)
        XCTAssertEqual(updated.raw, created.raw, "the pre-send update and a create-and-send differ on the wire")
        XCTAssertEqual(updated.threadId, created.threadId)
        let mime = String(decoding: try XCTUnwrap(Data(base64URLEncoded: updated.raw)), as: UTF8.self)
        XCTAssertTrue(mime.contains("In-Reply-To: <M@x>"), mime)
        XCTAssertTrue(mime.contains("References: <R@x> <M@x>"), mime)
    }

    /// An autosave passes no threading headers, exactly as before Task 5.
    func testAnUpdateWithoutThreadingHeadersCarriesNone() async throws {
        let api = FakeGmailAPI()
        _ = try await Composer(api: api, store: try MailStore(), accountId: Account.migratedID)
            .updateDraft(id: "d1", to: ["x@y.com"], subject: "S", text: "b", threadId: "t1")
        let mime = String(decoding: try XCTUnwrap(Data(base64URLEncoded: try XCTUnwrap(api.updatedDrafts.first).raw)),
                          as: UTF8.self)
        XCTAssertFalse(mime.contains("In-Reply-To"), mime)
        XCTAssertFalse(mime.contains("References"), mime)
    }

    /// GRE-512 Task 6: a reply's first autosave (a create) carries its threading headers, the same
    /// as the updates after it, so the draft Gmail holds is a reply from the start.
    func testASaveDraftCarriesThreadingHeadersWhenGiven() async throws {
        let api = FakeGmailAPI()
        let store = try MailStore()
        try await store.upsertAccount(Account(id: "second", email: "b@example.com", sortIndex: 1))
        _ = try await Composer(api: api, store: store, accountId: "second")
            .saveDraft(to: ["x@y.com"], subject: "Re: Hi", text: "b", threadId: "T",
                       inReplyTo: "<M@x>", references: ["<R@x>", "<M@x>"])
        let mime = String(decoding: try XCTUnwrap(Data(base64URLEncoded: try XCTUnwrap(api.createdDrafts.first).raw)),
                          as: UTF8.self)
        XCTAssertTrue(mime.contains("In-Reply-To: <M@x>"), mime)
        XCTAssertTrue(mime.contains("References: <R@x> <M@x>"), mime)
    }

    /// A new message's create carries none, exactly as before Task 6.
    func testASaveDraftWithoutThreadingHeadersCarriesNone() async throws {
        let api = FakeGmailAPI()
        _ = try await Composer(api: api, store: try MailStore(), accountId: Account.migratedID)
            .saveDraft(to: ["x@y.com"], subject: "S", text: "b")
        let mime = String(decoding: try XCTUnwrap(Data(base64URLEncoded: try XCTUnwrap(api.createdDrafts.first).raw)),
                          as: UTF8.self)
        XCTAssertFalse(mime.contains("In-Reply-To"), mime)
        XCTAssertFalse(mime.contains("References"), mime)
    }

    /// GRE-512 Task 6: a reopened draft's own In-Reply-To and References, read back from Gmail. A
    /// folded References value (`\r\n ` between ids) splits into the same ids as an unfolded one.
    func testThreadingHeadersReadsTheMessagesOwnHeaders() async throws {
        let api = FakeGmailAPI()
        api.messages = [GmailMessageMeta(id: "DM", threadId: "T", payload: .init(headers: [
            .init(name: "In-Reply-To", value: "<M@x>"),
            .init(name: "References", value: "<R@x>\r\n <M@x>")]))]
        let headers = try await Composer(api: api, store: try MailStore(), accountId: "second")
            .threadingHeaders(ofMessageID: "DM")
        XCTAssertEqual(headers.inReplyTo, "<M@x>")
        XCTAssertEqual(headers.references, ["<R@x>", "<M@x>"])
    }

    /// A draft of a new message has neither header: nil and empty, never an empty string.
    func testThreadingHeadersOfANonReplyAreEmpty() async throws {
        let api = FakeGmailAPI()
        api.messages = [GmailMessageMeta(id: "DM", threadId: "T", payload: .init(headers: []))]
        let headers = try await Composer(api: api, store: try MailStore(), accountId: "second")
            .threadingHeaders(ofMessageID: "DM")
        XCTAssertNil(headers.inReplyTo)
        XCTAssertEqual(headers.references, [])
    }

    /// Gmail cannot find the message (a draft replaced since the list was read): the read throws, and
    /// the caller decides what that means.
    func testThreadingHeadersOfAMissingMessageThrows() async throws {
        let c = Composer(api: FakeGmailAPI(), store: try MailStore(), accountId: "second")
        do {
            _ = try await c.threadingHeaders(ofMessageID: "gone")
            XCTFail("a missing message read as having no headers")
        } catch {}
    }

    func testDeleteDraftCallsAPIAndDeletesLocal() async throws {
        let api = FakeGmailAPI()
        let store = try MailStore()
        try await store.upsertDraft(Draft(id: "d1", messageId: nil, threadId: "t1"))
        let c = Composer(api: api, store: store)
        try await c.deleteDraft(id: "d1")
        XCTAssertEqual(api.deletedDraftIDs, ["d1"])
        let local = try await store.draft(id: "d1")
        XCTAssertNil(local)
    }

    func testDraftIDForMessageID() async throws {
        let api = FakeGmailAPI()
        api.drafts = [DraftRef(draftId: "d1", messageId: "m1", threadId: "t1"),
                      DraftRef(draftId: "d2", messageId: "m2", threadId: "t2")]
        let c = Composer(api: api, store: try MailStore())
        let id = try await c.draftID(forMessageID: "m2")
        XCTAssertEqual(id, "d2")
        let none = try await c.draftID(forMessageID: "nope")
        XCTAssertNil(none)
    }
}

/// A saved draft has to appear AT ONCE, not on the next sync tick (founder-reported 2026-09-22:
/// "creating a draft in a thread, saving it, takes a while for that draft to actually appear...
/// about 15 to 30 seconds. it seems as if it disappears for a while").
///
/// The delay was structural: a draft is created server-side, and nothing wrote it locally, so it was
/// invisible until a delta ingested it. This is GRE-280a's deferred "optimistic draft-in-list".
final class OptimisticDraftTests: XCTestCase {
    private func store() async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertLabels([Label(id: "INBOX", name: "Inbox", type: "system")])
        try await s.upsertThreads([Thread(id: "T1")])
        try await s.upsertMessages([Message(id: "M1", threadId: "T1", sender: "a@x.com",
                                            subject: "Hello", internalDate: Date(timeIntervalSince1970: 1))])
        try await s.upsertMessageLabels([MessageLabel(messageId: "M1", labelId: "INBOX")])
        return s
    }

    func testASavedReplyIsInTheConversationImmediately() async throws {
        let s = try await store()
        let api = FakeGmailAPI()
        api.nextDraftRef = DraftRef(draftId: "d1", messageId: "DM1", threadId: "T1")

        _ = try await Composer(api: api, store: s).saveDraft(
            to: ["b@x.com"], subject: "Re: Hello", text: "half a thought", threadId: "T1")

        let msgs = try await s.messages(inThread: "T1")
        XCTAssertEqual(msgs.map(\.id), ["M1", "DM1"], "the draft was not in its conversation")
        let labels = try await s.labelIDs(forMessage: "DM1")
        XCTAssertTrue(labels.contains("DRAFT"), "the row would not read as a draft")
        XCTAssertEqual(msgs.last?.subject, "Re: Hello")
        XCTAssertEqual(msgs.last?.snippet, "half a thought")
        XCTAssertEqual(msgs.last?.toRecipients, "b@x.com")
    }

    /// A brand-new message has no local thread, and `message.threadId` is a NOT NULL FK, so the
    /// thread has to be created first or the insert throws (the err-19 trap this project has hit).
    func testANewMessageDraftCreatesItsThread() async throws {
        let s = try await store()
        let api = FakeGmailAPI()
        api.nextDraftRef = DraftRef(draftId: "d2", messageId: "DM2", threadId: "TNEW")

        _ = try await Composer(api: api, store: s).saveDraft(
            to: ["b@x.com"], subject: "New", text: "hi", threadId: nil)

        let msgs = try await s.messages(inThread: "TNEW")
        XCTAssertEqual(msgs.map(\.id), ["DM2"])
    }

    /// The DRAFT label is inserted only if absent. A blind upsert would rewrite a synced label's
    /// name, which is what the sidebar renders.
    func testASyncedDraftLabelKeepsItsName() async throws {
        let s = try await store()
        try await s.upsertLabels([Label(id: "DRAFT", name: "Entwürfe", type: "system")])
        let api = FakeGmailAPI()
        api.nextDraftRef = DraftRef(draftId: "d3", messageId: "DM3", threadId: "T1")

        _ = try await Composer(api: api, store: s).saveDraft(
            to: ["b@x.com"], subject: "Re: Hello", text: "x", threadId: "T1")

        let all = try await s.allLabels(accounts: [Account.migratedID])
        XCTAssertEqual(all.first { $0.id == "DRAFT" }?.name, "Entwürfe",
                       "saving a draft renamed the user's own Drafts mailbox")
    }
}

/// The address a draft was written from, recorded locally (GRE-199, review N2).
///
/// `placeLocally` is the optimistic write that makes a saved draft appear at once instead of waiting
/// up to 60s for a sync. It left `sender` nil on purpose, which was right while nothing read it — and
/// wrong the moment the alias picker started recovering a reopened draft's From from that row.
final class DraftSenderTests: XCTestCase {
    private func saved(from: String?) async throws -> Message? {
        let api = FakeGmailAPI()
        api.nextDraftRef = DraftRef(draftId: "d1", messageId: "m1", threadId: "t1")
        let store = try MailStore()
        _ = try await Composer(api: api, store: store)
            .saveDraft(to: ["x@y.com"], subject: "S", text: "b", from: from)
        return try await store.message(id: "m1")
    }

    /// The reachable flow: choose an alias, Save Draft, reopen before the next poll ingests it (up to
    /// 15s focused), type one character. `updateDraft` REPLACES Gmail's copy, so a nil From there
    /// erased the alias on the server too, after which nothing could restore it.
    func testADraftSavedFromAnAliasRecordsIt() async throws {
        let m = try await saved(from: "Greenwich Steps <hello@greystoneco.example>")
        XCTAssertEqual(m?.sender, "Greenwich Steps <hello@greystoneco.example>")
    }

    /// Still nil for the account's own default, which is what the request carried. Resolving it would
    /// cost a `/profile` round trip on every autosave, and a nil sender is simply dropped from a
    /// thread's participant list rather than claiming one.
    func testTheDefaultAddressIsStillNotGuessedAt() async throws {
        let m = try await saved(from: nil)
        XCTAssertNil(m?.sender)
    }
}

/// `Composer` writes and resolves drafts in ITS OWN account (GRE-512), not a hardcoded one.
///
/// Both accounts hold the SAME message id `M` in the SAME thread `T` (as `CollidingIdentityTests`
/// does for reads), so a `Composer` that fell back to `Account.migratedID` would not fail loudly: it
/// would silently overwrite the first account's already-existing "A mail" row instead of writing the
/// second account's own, and a fixture with only one account's mail in it could not catch that. Every
/// test here builds its `Composer` for "second" and asserts both sides.
final class ComposerAccountScopingTests: XCTestCase {
    static let a = Account.migratedID
    static let b = "second"

    private func twoAccountStore() async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertAccount(Account(id: Self.a, email: "a@example.com", sortIndex: 0))
        try await s.upsertAccount(Account(id: Self.b, email: "b@example.com", sortIndex: 1))
        for acct in [Self.a, Self.b] {
            try await s.upsertThreads([Thread(id: "T", accountId: acct)])
            try await s.upsertMessages([Message(id: "M", threadId: "T", subject: "A mail",
                                                internalDate: Date(timeIntervalSince1970: 1), accountId: acct)])
        }
        return s
    }

    /// `saveDraft`'s optimistic write (`placeLocally`) files the thread, message and DRAFT label rows
    /// it places under the composer's own account, leaving the first account's colliding `M` alone.
    func testSaveDraftFilesLocalRowsUnderItsOwnAccount() async throws {
        let s = try await twoAccountStore()
        let api = FakeGmailAPI()
        // The draft's message and thread ids COLLIDE with the fixture's already-seeded first-account
        // row, so a wrong-account write lands ON that row rather than throwing.
        api.nextDraftRef = DraftRef(draftId: "d-b", messageId: "M", threadId: "T")

        let ref = try await Composer(api: api, store: s, accountId: Self.b).saveDraft(
            to: ["x@y.com"], subject: "B's draft", text: "hi", threadId: "T")
        XCTAssertEqual(ref.draftId, "d-b")

        let bDraft = try await s.draft(id: "d-b", accountId: Self.b)
        XCTAssertEqual(bDraft?.id, "d-b", "the draft row was not filed under the second account")
        let aDraft = try await s.draft(id: "d-b", accountId: Self.a)
        XCTAssertNil(aDraft, "the draft row leaked into the first account")

        let bMessage = try await s.message(id: "M", accountId: Self.b)
        XCTAssertEqual(bMessage?.subject, "B's draft",
                       "the optimistic message write did not reach the second account")
        let aMessage = try await s.message(id: "M", accountId: Self.a)
        XCTAssertEqual(aMessage?.subject, "A mail",
                       "the first account's colliding message was overwritten by the second account's draft")

        let bLabels = try await s.labelIDs(forMessage: "M", accountId: Self.b)
        XCTAssertTrue(bLabels.contains("DRAFT"), "the second account's message was not labeled DRAFT")
        let aLabels = try await s.labelIDs(forMessage: "M", accountId: Self.a)
        XCTAssertFalse(aLabels.contains("DRAFT"), "the DRAFT label leaked onto the first account's message")
    }

    /// A brand-new message has no pre-existing thread on either side, which is what makes the thread
    /// write itself observable: a `Composer` that filed it under the first account would leave it
    /// missing from the second account entirely, rather than merely overwriting a colliding row.
    func testANewMessageDraftCreatesItsThreadUnderItsOwnAccount() async throws {
        let s = try await twoAccountStore()
        let api = FakeGmailAPI()
        api.nextDraftRef = DraftRef(draftId: "d-new", messageId: "MNEW", threadId: "TNEW")

        _ = try await Composer(api: api, store: s, accountId: Self.b).saveDraft(
            to: ["x@y.com"], subject: "New", text: "hi", threadId: nil)

        let bThread = try await s.thread(id: "TNEW", accountId: Self.b)
        XCTAssertNotNil(bThread, "the new thread was not created under the second account")
        let aThread = try await s.thread(id: "TNEW", accountId: Self.a)
        XCTAssertNil(aThread, "the new thread was created under the first account instead")
    }

    /// The check that skips re-inserting an already-synced DRAFT label has to read the composer's OWN
    /// account: `OptimisticDraftTests.testASyncedDraftLabelKeepsItsName` pins this for a single
    /// account, where a wrong-account read would look merely idempotent (no second label to collide
    /// with). Giving the second account its own differently-named DRAFT label makes a wrong-account
    /// read observable: it would find nothing under the account it actually checked, "helpfully"
    /// upsert a plain "DRAFT" row keyed to this account, and blow away the synced localized name.
    func testASyncedDraftLabelKeepsItsNameForItsOwnAccount() async throws {
        let s = try await twoAccountStore()
        try await s.upsertLabels([Label(id: "DRAFT", name: "Entwürfe", type: "system", accountId: Self.b)])
        let api = FakeGmailAPI()
        api.nextDraftRef = DraftRef(draftId: "d-b2", messageId: "MNEW2", threadId: "TNEW2")

        _ = try await Composer(api: api, store: s, accountId: Self.b).saveDraft(
            to: ["x@y.com"], subject: "Re: Hello", text: "x", threadId: nil)

        let bLabels = try await s.allLabels(accounts: [Self.b])
        XCTAssertEqual(bLabels.first { $0.id == "DRAFT" }?.name, "Entwürfe",
                       "saving a draft renamed the second account's own Drafts mailbox")
    }

    /// `deleteDraft` deletes only the composer's own account's row, even when the other account has a
    /// draft under the exact same id.
    func testDeleteDraftLeavesTheOtherAccountsSameIdRow() async throws {
        let s = try await twoAccountStore()
        try await s.upsertDraft(Draft(id: "D", messageId: nil, threadId: "T", accountId: Self.a))
        try await s.upsertDraft(Draft(id: "D", messageId: nil, threadId: "T", accountId: Self.b))
        let api = FakeGmailAPI()

        try await Composer(api: api, store: s, accountId: Self.b).deleteDraft(id: "D")

        XCTAssertEqual(api.deletedDraftIDs, ["D"])
        let bDraft = try await s.draft(id: "D", accountId: Self.b)
        XCTAssertNil(bDraft, "the second account's draft row survived its own delete")
        let aDraft = try await s.draft(id: "D", accountId: Self.a)
        XCTAssertNotNil(aDraft, "the first account's same-id draft row was deleted by the second account's delete")
    }

    /// `updateDraft` rewrites the draft row of the composer's OWN account (GRE-512 Task 2: an autosave on
    /// a second account's draft goes through here). Both accounts hold draft "D" pointing at their own
    /// colliding message "M"; the fake's update answers with no message id, so the row the update
    /// writes is the one whose `messageId` goes nil. A wrong-account upsert would clear the first
    /// account's row instead and leave the second's stale.
    func testUpdateDraftRewritesOnlyItsOwnAccountsCollidingDraftRow() async throws {
        let s = try await twoAccountStore()
        try await s.upsertDraft(Draft(id: "D", messageId: "M", threadId: "T", accountId: Self.a))
        try await s.upsertDraft(Draft(id: "D", messageId: "M", threadId: "T", accountId: Self.b))
        let api = FakeGmailAPI()

        _ = try await Composer(api: api, store: s, accountId: Self.b).updateDraft(
            id: "D", to: ["x@y.com"], subject: "B's edit", text: "edited", threadId: "T")

        XCTAssertEqual(api.updatedDraftIDs, ["D"])
        let bDraft = try await s.draft(id: "D", accountId: Self.b)
        XCTAssertNotNil(bDraft, "the second account's draft row vanished")
        XCTAssertNil(bDraft?.messageId, "the update did not rewrite the second account's own draft row")
        let aDraft = try await s.draft(id: "D", accountId: Self.a)
        XCTAssertEqual(aDraft?.messageId, "M",
                       "the second account's update rewrote the first account's colliding draft row")
    }

    /// `sendDraft`'s local bookkeeping (removing the now-sent draft row) acts only on the composer's
    /// own account, even when the other account has a draft under the exact same id.
    func testSendDraftClearsOnlyItsOwnAccountsDraftRow() async throws {
        let s = try await twoAccountStore()
        try await s.upsertDraft(Draft(id: "D", messageId: nil, threadId: "T", accountId: Self.a))
        try await s.upsertDraft(Draft(id: "D", messageId: nil, threadId: "T", accountId: Self.b))
        let api = FakeGmailAPI()

        let sent = try await Composer(api: api, store: s, accountId: Self.b).sendDraft(id: "D")

        XCTAssertEqual(sent.id, "sent-1")
        XCTAssertEqual(api.sentDraftIDs, ["D"])
        let bDraft = try await s.draft(id: "D", accountId: Self.b)
        XCTAssertNil(bDraft, "the second account's draft row survived its own send")
        let aDraft = try await s.draft(id: "D", accountId: Self.a)
        XCTAssertNotNil(aDraft, "the first account's same-id draft row was deleted by the second account's send")
    }

    // MARK: - The local copy follows what Gmail does to the draft's MESSAGE (live, 2026-10-16)

    /// The reply's parent in thread-1, and a message with the SAME id as the draft's in another account,
    /// so a delete that ignored either the draft or the account would take the wrong mail.
    private func draftStore() async throws -> (MailStore, FakeGmailAPI, Composer) {
        let store = try MailStore()
        try await store.upsertAccount(Account(id: "second", email: "b@x.com", sortIndex: 1))
        try await store.upsertThreads([Thread(id: "thread-1", accountId: "second"),
                                       Thread(id: "other-t", accountId: Account.migratedID)])
        try await store.upsertMessages([
            Message(id: "parent", threadId: "thread-1", subject: "Hi", accountId: "second"),
            Message(id: "dmsg-1", threadId: "other-t", subject: "same id, other account", accountId: Account.migratedID),
        ])
        let api = FakeGmailAPI()
        return (store, api, Composer(api: api, store: store, accountId: "second"))
    }

    private func ids(_ store: MailStore, account: String = "second", thread: String = "thread-1") async throws -> [String] {
        try await store.messages(inThread: thread, accountId: account).map(\.id).sorted()
    }

    /// Live: every autosave left its previous copy listed, so a reply typed for a while showed several
    /// drafts until the next sync. Gmail deletes the replaced message; the local copy now does too.
    func testAnUpdateRemovesTheMessageItReplaced() async throws {
        let (store, api, c) = try await draftStore()
        _ = try await c.saveDraft(to: ["x@y.com"], subject: "Re: Hi", text: "a", threadId: "thread-1")
        let before = try await ids(store)
        XCTAssertEqual(before, ["dmsg-1", "parent"])
        api.updatedDraftMessageIDs = ["dmsg-2", "dmsg-3"]
        _ = try await c.updateDraft(id: "draft-1", to: ["x@y.com"], subject: "Re: Hi", text: "ab", threadId: "thread-1")
        _ = try await c.updateDraft(id: "draft-1", to: ["x@y.com"], subject: "Re: Hi", text: "abc", threadId: "thread-1")
        let after = try await ids(store)
        XCTAssertEqual(after, ["dmsg-3", "parent"], "an autosave left its previous copy behind")
        let draft = try await store.draft(id: "draft-1", accountId: "second")
        XCTAssertEqual(draft?.messageId, "dmsg-3")
        // Its body is the text just saved, so nothing downloads it after each autosave.
        let body = try await store.body(messageID: "dmsg-3", accountId: "second")
        XCTAssertEqual(body?.plain, "abc")
        let otherAccount = try await ids(store, account: Account.migratedID, thread: "other-t")
        XCTAssertEqual(otherAccount, ["dmsg-1"], "another account's message with the same id was deleted")
    }

    /// Live: Don't Save deleted the draft record and left its message listed until the next sync.
    /// `drafts.delete` deletes the message permanently, so the local copy now does too.
    func testDeletingADraftRemovesItsMessage() async throws {
        let (store, api, c) = try await draftStore()
        _ = try await c.saveDraft(to: ["x@y.com"], subject: "Re: Hi", text: "a", threadId: "thread-1")
        try await c.deleteDraft(id: "draft-1")
        XCTAssertEqual(api.deletedDraftIDs, ["draft-1"])
        let after = try await ids(store)
        XCTAssertEqual(after, ["parent"], "the discarded draft is still listed")
        let draft = try await store.draft(id: "draft-1", accountId: "second")
        XCTAssertNil(draft)
        let otherAccount = try await ids(store, account: Account.migratedID, thread: "other-t")
        XCTAssertEqual(otherAccount, ["dmsg-1"], "another account's message with the same id was deleted")
    }

    /// A draft with an attachment keeps its body out of the store: its attachments reach the store only
    /// through a download, which a stored body would suppress.
    func testADraftWithAnAttachmentIsNotGivenALocalBody() async throws {
        let (store, _, c) = try await draftStore()
        let file = OutgoingAttachment(filename: "a.txt", mimeType: "text/plain", data: Data("hi".utf8))
        _ = try await c.saveDraft(to: ["x@y.com"], subject: "Re: Hi", text: "a", attachments: [file],
                                  threadId: "thread-1")
        let body = try await store.body(messageID: "dmsg-1", accountId: "second")
        XCTAssertNil(body)
    }

    // MARK: GRE-198, a draft changed in Gmail while open here

    func testDraftMessageIDAsksGmail() async throws {
        let api = FakeGmailAPI()
        api.draftMessageIDs = ["d1": "m9"]
        let id = try await Composer(api: api, store: try MailStore(), accountId: "second").draftMessageID(ofDraft: "d1")
        XCTAssertEqual(id, "m9")
    }

    /// Use Gmail's version: the newer copy comes into the store under this account with its headers,
    /// the draft row points at it, and the copy this window had is gone, as after a write of our own.
    func testAdoptingGmailsVersionStoresItAndDropsTheOldCopy() async throws {
        let api = FakeGmailAPI()
        let store = try await twoAccountStore()
        let c = Composer(api: api, store: store, accountId: Self.b)
        api.nextDraftRef = DraftRef(draftId: "d1", messageId: "old", threadId: "T")
        _ = try await c.saveDraft(to: ["x@y.com"], subject: "Mine", text: "mine")
        api.messages = [GmailMessageMeta(id: "new", threadId: "T", labelIds: ["DRAFT"], internalDate: "2000",
                                         payload: .init(headers: [.init(name: "Subject", value: "Theirs")]))]
        try await c.adoptDraftVersion(draftId: "d1", messageID: "new")
        let adopted = try await store.message(id: "new", accountId: Self.b)
        XCTAssertEqual(adopted?.subject, "Theirs")
        let draft = try await store.draft(id: "d1", accountId: Self.b)
        XCTAssertEqual(draft?.messageId, "new")
        let old = try await store.message(id: "old", accountId: Self.b)
        XCTAssertNil(old)
    }

    /// Keep Mine (GRE-198, live check 2026-11-04): the local copy of the version Gmail deleted goes, in
    /// this account only, and never the message the draft holds.
    func testAReplacedCopyIsDroppedButNotTheDraftsOwn() async throws {
        let api = FakeGmailAPI()
        let store = try await twoAccountStore()
        let c = Composer(api: api, store: store, accountId: Self.b)
        api.nextDraftRef = DraftRef(draftId: "d1", messageId: "mine", threadId: "T")
        _ = try await c.saveDraft(to: ["x@y.com"], subject: "Mine", text: "mine")
        try await c.dropReplacedDraftCopy(messageID: "mine", draftId: "d1")
        let own = try await store.message(id: "mine", accountId: Self.b)
        XCTAssertNotNil(own, "the draft's own message stays")
        try await c.dropReplacedDraftCopy(messageID: "M", draftId: "d1")
        let theirs = try await store.message(id: "M", accountId: Self.b)
        let otherAccount = try await store.message(id: "M", accountId: Self.a)
        XCTAssertNil(theirs)
        XCTAssertNotNil(otherAccount, "another account's message with the same id is untouched")
    }

    /// Live check 2026-11-04: after a save the reading pane showed "?" for the user's own draft until a
    /// sync, since a write from the default address names no sender. A save keeps the sender the copy
    /// it replaces already had, when that is this account's own address.
    private func savedDraftWithSyncedSender(_ sender: String) async throws -> (Composer, MailStore, FakeGmailAPI) {
        let api = FakeGmailAPI()
        let store = try await twoAccountStore()
        let c = Composer(api: api, store: store, accountId: Self.b)
        api.nextDraftRef = DraftRef(draftId: "d1", messageId: "v1", threadId: "T")
        _ = try await c.saveDraft(to: ["x@y.com"], subject: "Mine", text: "mine")
        try await store.upsertMessages([Message(id: "v1", threadId: "T", sender: sender, subject: "Mine",
                                                internalDate: Date(), accountId: Self.b)])
        return (c, store, api)
    }

    func testASaveKeepsTheOwnSenderTheLastCopyHad() async throws {
        let (c, store, api) = try await savedDraftWithSyncedSender("B Person <B@example.com>")
        api.updatedDraftMessageIDs = ["v2"]
        _ = try await c.updateDraft(id: "d1", to: ["x@y.com"], subject: "Mine", text: "mine, more", threadId: "T")
        let v2 = try await store.message(id: "v2", accountId: Self.b)
        XCTAssertEqual(v2?.sender, "B Person <B@example.com>")
    }

    /// Back from an alias to the default address: the alias is not carried forward.
    func testASaveDoesNotCarryAnAliasForward() async throws {
        let (c, store, api) = try await savedDraftWithSyncedSender("B Alias <alias@example.com>")
        api.updatedDraftMessageIDs = ["v2"]
        _ = try await c.updateDraft(id: "d1", to: ["x@y.com"], subject: "Mine", text: "mine, more", threadId: "T")
        let v2 = try await store.message(id: "v2", accountId: Self.b)
        XCTAssertNil(v2?.sender)
    }

    /// Keep Mine: the window's copy takes the sender of Gmail's version as that goes.
    func testDroppingGmailsVersionHandsItsOwnSenderOn() async throws {
        let api = FakeGmailAPI()
        let store = try await twoAccountStore()
        let c = Composer(api: api, store: store, accountId: Self.b)
        api.nextDraftRef = DraftRef(draftId: "d1", messageId: "mine", threadId: "T")
        _ = try await c.saveDraft(to: ["x@y.com"], subject: "Mine", text: "mine")
        try await store.upsertMessages([Message(id: "M", threadId: "T", sender: "B Person <b@example.com>",
                                                subject: "Theirs", internalDate: Date(), accountId: Self.b)])
        try await c.dropReplacedDraftCopy(messageID: "M", draftId: "d1")
        let mine = try await store.message(id: "mine", accountId: Self.b)
        XCTAssertEqual(mine?.sender, "B Person <b@example.com>")
    }

    /// Gmail's copy did not arrive: said, and the old copy stays (nothing to open otherwise).
    func testAdoptingAVersionGmailNoLongerHasThrowsAndKeepsTheOldCopy() async throws {
        let api = FakeGmailAPI()
        let store = try await twoAccountStore()
        let c = Composer(api: api, store: store, accountId: Self.b)
        api.nextDraftRef = DraftRef(draftId: "d1", messageId: "old", threadId: "T")
        _ = try await c.saveDraft(to: ["x@y.com"], subject: "Mine", text: "mine")
        do { try await c.adoptDraftVersion(draftId: "d1", messageID: "new"); XCTFail("should throw") }
        catch is Composer.DraftVersionMissing {}
        let old = try await store.message(id: "old", accountId: Self.b)
        XCTAssertNotNil(old)
    }
}

/// After every commit, counts messages with no DRAFT label (the only messages here are drafts).
private final class UnlabelledDraftWatcher: TransactionObserver, @unchecked Sendable {
    private(set) var worst = 0
    func observes(eventsOfKind eventKind: DatabaseEventKind) -> Bool { true }
    func databaseDidChange(with event: DatabaseEvent) {}
    func databaseDidCommit(_ db: Database) {
        let n = (try? Int.fetchOne(db, sql: """
            SELECT COUNT(*) FROM message m WHERE NOT EXISTS (
                SELECT 1 FROM message_label l
                WHERE l.accountId = m.accountId AND l.messageId = m.id AND l.labelId = 'DRAFT')
            """)) ?? 0
        worst = max(worst, n ?? 0)
    }
    func databaseDidRollback(_ db: Database) {}
}
