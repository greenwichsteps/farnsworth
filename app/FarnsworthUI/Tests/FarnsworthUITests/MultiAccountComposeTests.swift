import XCTest
import AppKit
@testable import FarnsworthUI
import MailStore

/// GRE-512: every draft, send and From lookup a compose makes carries the account it sends from.
///
/// A message sent from the wrong mailbox cannot be taken back, so every fixture here has BOTH accounts
/// holding the same message id `M` in the same thread `T`: a compose that fell back to the first
/// account would still find a message, still quote something and still send, just from the wrong
/// place. The doubles record the account of EVERY seam call, and the tests assert the whole list, so a
/// single stray call under the other account fails them.
@MainActor
final class MultiAccountComposeTests: XCTestCase {
    nonisolated static let a = Account.migratedID
    nonisolated static let b = "second"
    nonisolated static let aEmail = "a@example.com"
    nonisolated static let bEmail = "b@example.com"

    // MARK: recording doubles

    /// Parks a `RecordingComposing` call (`saveDraft` or `deleteDraft`) for a specific account until
    /// `release()`, so a test can act on the model while that write is still in flight (GRE-512 fix
    /// round 1, C1/C2). Same shape as `ComposeModelTests.SendGate`, except it holds a LIST of waiters
    /// (fix round 2, item 5): a single-slot `waiter` var meant a regression that made a SECOND call
    /// enter the same gate silently overwrote the first caller's continuation, which then hung forever
    /// -- `testASecondPickDuringAMoveIsRefused` caught this the hard way (a 30s test-runner timeout,
    /// not a clean assertion failure) when its own mutation check removed the guard it exists to pin.
    actor SaveGate {
        private var waiters: [CheckedContinuation<Void, Never>] = []
        private var released = false
        private var enteredCount = 0

        func hasEntered() -> Bool { enteredCount > 0 }
        /// How many calls have reached `enter()` so far, released or not (fix round 2, item 5): lets a
        /// test assert "no SECOND call happened yet" precisely, rather than only "at least one did".
        func entryCount() -> Int { enteredCount }

        func enter() async {
            enteredCount += 1
            if released { return }
            await withCheckedContinuation { waiters.append($0) }
        }

        func release() {
            released = true
            let toResume = waiters
            waiters = []
            for waiter in toResume { waiter.resume() }
        }
    }

    /// Polls `condition` until it holds, bounded (fix round 3, item 1): XCTest has no default
    /// per-test timeout, so an unbounded `while` polling for a signal a mutation just removed spins
    /// the test runner (and CI) forever instead of failing. ~5 seconds at 1ms per attempt: generous
    /// against real scheduling slowness, far short of any wall-clock bound the test RUN itself is
    /// given. Callers still supply their own `XCTFail` message and cleanup (releasing a gate, awaiting
    /// a spawned `Task`) on a `false` return, since what needs releasing differs per call site.
    private func waitUntil(_ condition: () async -> Bool) async -> Bool {
        for _ in 0..<5000 {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(1))
        }
        return false
    }

    /// Records every `MailComposing` call with the account it named.
    final class RecordingComposing: MailComposing, @unchecked Sendable {
        struct Call: Equatable { let name: String; let accountId: String; var draftId: String? = nil }
        private(set) var calls: [Call] = []
        /// What each account's own draft listing resolves a message to. Distinct per account, so a
        /// resolution through the wrong account hands back the wrong draft id.
        var draftIDsByAccount: [String: String] = [:]
        /// The original message's To and Cc as Gmail would return them. `replyContext(all: true)` drops
        /// every address in `selfAddresses` from them, which is what the foundation's
        /// `Composer.replyRecipients` does, so the model's cc shows the effect of the set it passed.
        var originalRecipients: [String] = []
        private(set) var replyContextSelfAddressSets: [Set<String>] = []
        var nextDraftID = "new-draft"
        /// Per-account override for the id `saveDraft` returns, so a test racing a create in TWO
        /// accounts (a stuck autosave in one, a move's create in the other) can tell them apart by id
        /// rather than by timing (GRE-512 fix round 1). Falls back to `nextDraftID` when unset.
        var nextDraftIDByAccount: [String: String] = [:]
        /// Parks `saveDraft` for the named account until released (fix round 1, C1/C2).
        var saveDraftGate: (accountId: String, gate: SaveGate)?
        /// Parks `deleteDraft` for the named account until released (fix round 2, item 4): lets a test
        /// hold the move's TRAILING old-draft delete open, to check what happens to a followup autosave
        /// scheduled around it.
        var deleteDraftGate: (accountId: String, gate: SaveGate)?
        /// A `saveDraft` for this account throws instead of creating one, for the move-a-draft failure
        /// path (spec 2.5): the create must fail BEFORE anything about the old draft or the old
        /// sending account is touched.
        var saveDraftFailsForAccount: String?
        /// Every `updateDraft` throws (final review, C1): the Edit Draft flush before a send failing.
        var updateDraftFails = false
        /// How many more times a delete of this draft id throws before it succeeds (final review, C4).
        /// `Int.max` for a delete that never succeeds.
        var deleteDraftFailures: [String: Int] = [:]
        /// How many more `resolveDraftID` calls come back nil before the real answer (C2's retry).
        var resolveMissesRemaining = 0
        /// `saveDraft` throws `CancellationError` if its task was cancelled while it was parked, the
        /// way `URLSession` does for a real create (final review, C3). Off by default, so no existing
        /// test changes meaning.
        var saveDraftHonoursCancellation = false
        struct Boom: Error {}

        /// What each `saveDraft` wrote (GRE-512 Task 6): its threading headers and thread.
        struct Save { let accountId: String; let threadId: String?; let inReplyTo: String?; let references: [String] }
        private(set) var saves: [Save] = []
        func saveDraft(to: [String], cc: [String], bcc: [String], subject: String, text: String?, html: String?,
                       attachments: [ComposeAttachment], threadId: String?, from: String?,
                       inReplyTo: String?, references: [String],
                       accountId: String) async throws -> DraftWrite {
            let created = nextDraftIDByAccount[accountId] ?? nextDraftID
            calls.append(Call(name: "saveDraft", accountId: accountId, draftId: created))
            saves.append(Save(accountId: accountId, threadId: threadId, inReplyTo: inReplyTo, references: references))
            if let gated = saveDraftGate, gated.accountId == accountId { await gated.gate.enter() }
            if saveDraftHonoursCancellation { try Task.checkCancellation() }
            if accountId == saveDraftFailsForAccount { throw Boom() }
            return DraftWrite(draftId: created, messageId: nil)
        }
        /// What each `updateDraft` wrote (GRE-512 Task 5), so a test can check the pre-send write of an
        /// autosaved draft carries what a create-and-send would have: subject, body with signature,
        /// threading headers, thread, From.
        struct Update { let draftId: String; let accountId: String; let to: [String]; let subject: String
                        let text: String?
                        let html: String?; let attachments: [ComposeAttachment]; let threadId: String?
                        let from: String?; let inReplyTo: String?; let references: [String] }
        private(set) var updates: [Update] = []
        func updateDraft(id: String, to: [String], cc: [String], bcc: [String], subject: String, text: String?,
                         html: String?, attachments: [ComposeAttachment], threadId: String?, from: String?,
                         inReplyTo: String?, references: [String], accountId: String) async throws -> DraftWrite {
            calls.append(Call(name: "updateDraft", accountId: accountId, draftId: id))
            if updateDraftFails { throw Boom() }
            updates.append(Update(draftId: id, accountId: accountId, to: to, subject: subject, text: text, html: html,
                                  attachments: attachments, threadId: threadId, from: from,
                                  inReplyTo: inReplyTo, references: references))
            return DraftWrite(draftId: id, messageId: nil)
        }
        /// No message ids here, so never a conflict (GRE-198 is `ComposeModelTests`' and `DraftConflictTests`').
        func draftMessageID(id: String, accountId: String) async throws -> String? { nil }
        func adoptDraftVersion(draftId: String, messageID: String, accountId: String) async throws {}
        func dropReplacedDraftCopy(messageID: String, draftId: String, accountId: String) async throws {}
        func deleteDraft(id: String, accountId: String) async throws {
            calls.append(Call(name: "deleteDraft", accountId: accountId, draftId: id))
            if let gated = deleteDraftGate, gated.accountId == accountId { await gated.gate.enter() }
            if let remaining = deleteDraftFailures[id], remaining > 0 {
                deleteDraftFailures[id] = remaining == Int.max ? Int.max : remaining - 1
                throw Boom()
            }
        }
        func resolveDraftID(messageID: String, accountId: String) async throws -> String? {
            calls.append(Call(name: "resolveDraftID", accountId: accountId))
            if resolveMissesRemaining > 0 { resolveMissesRemaining -= 1; return nil }
            return draftIDsByAccount[accountId]
        }
        /// Each account's draft `DM`'s own threading headers, as Gmail would return them (GRE-512 Task 6).
        /// Per account, so a read through the wrong account hands back the wrong headers.
        var threadingHeadersByAccount: [String: ThreadingHeaders] = [:]
        /// How many more `threadingHeaders` reads throw before one succeeds. `Int.max` never succeeds.
        var threadingHeaderFailures = 0
        func threadingHeaders(messageID: String, accountId: String) async throws -> ThreadingHeaders {
            calls.append(Call(name: "threadingHeaders", accountId: accountId))
            if threadingHeaderFailures > 0 {
                if threadingHeaderFailures != Int.max { threadingHeaderFailures -= 1 }
                throw Boom()
            }
            return threadingHeadersByAccount[accountId] ?? .none
        }
        func replyContext(parentID: String, all: Bool, selfAddresses: Set<String>,
                          accountId: String) async throws -> ReplyContext {
            calls.append(Call(name: "replyContext", accountId: accountId))
            replyContextSelfAddressSets.append(selfAddresses)
            let mine = Set(selfAddresses.map { $0.lowercased() })
            let cc = all ? originalRecipients.filter { !mine.contains($0.lowercased()) } : []
            return ReplyContext(to: "jane@x.com", cc: cc.joined(separator: ", "), subject: "Re: Hi",
                                inReplyTo: "<M@x>", references: ["<M@x>"], threadId: "T")
        }
    }

    /// Records every enqueue with the account it named, and every undo.
    final class RecordingOutbox: Outboxing, @unchecked Sendable {
        struct Enqueue: Equatable { let kind: String; let accountId: String; var draftId: String? = nil }
        private(set) var enqueues: [Enqueue] = []
        private(set) var undone: [String] = []
        private var counter = 0
        /// Fix round 3, item 5: lets a test pause `enqueue` mid-flight, the way `SaveGate` already
        /// pauses `RecordingComposing.saveDraft`/`deleteDraft`, to simulate a slow send (large
        /// attachments) and prove an autosave that starts during it cannot create an orphan draft.
        var enqueueGate: SaveGate?
        /// How many more enqueues (either kind) throw, a local disk or database failure (round 3).
        var enqueueFailures = 0
        struct Boom: Error {}

        func enqueue(to: String, cc: String, bcc: String, subject: String, text: String?, html: String?,
                     attachments: [ComposeAttachment], inReplyTo: String?, references: [String],
                     threadId: String?, sendAfter: Date?, from: String?, accountId: String) async throws -> String {
            if let enqueueGate { await enqueueGate.enter() }
            if enqueueFailures > 0 { enqueueFailures -= 1; throw Boom() }
            enqueues.append(Enqueue(kind: "content", accountId: accountId))
            counter += 1
            return "entry-\(counter)"
        }
        /// The thread and subject each `enqueueExistingDraft` was handed (GRE-512 Task 5).
        private(set) var existingDraftThreadIds: [String?] = []
        private(set) var existingDraftSubjects: [String] = []
        private(set) var holds: [Date?] = []
        func enqueueExistingDraft(draftId: String, threadId: String?, toSummary: String, subject: String,
                                  sendAfter: Date?, accountId: String) async throws -> String {
            // Parks this path too (GRE-512 Task 5): a new message with an autosaved draft is now sent
            // through it, so a test holding "the enqueue" must hold whichever one the send takes.
            if let enqueueGate { await enqueueGate.enter() }
            if enqueueFailures > 0 { enqueueFailures -= 1; throw Boom() }
            existingDraftThreadIds.append(threadId)
            existingDraftSubjects.append(subject)
            holds.append(sendAfter)
            enqueues.append(Enqueue(kind: "existingDraft", accountId: accountId, draftId: draftId))
            counter += 1
            return "entry-\(counter)"
        }
        func flush() async -> [AccountSyncFailure] { [] }
        func flushIgnoringHolds() async -> [AccountSyncFailure] { [] }
        func retry(id: String) async {}
        func cancel(id: String) async {}
        func undo(id: String) async -> Bool { undone.append(id); return true }
        func entries(accounts: Set<String>) async -> [OutboxUIEntry] { [] }
    }

    /// Records which account's From addresses were asked for.
    final class RecordingSendAs: SendAsListing, @unchecked Sendable {
        private(set) var requested: [String] = []
        /// Accounts whose sendAs list comes back empty -- an unreadable list, or genuinely none (fix
        /// round 1, I2).
        var emptyForAccounts: Set<String> = []
        /// Per-account signature, so a test can tell which account's identity actually ended up
        /// selected without constructing an ad hoc identity that `selectIdentity`'s membership guard
        /// (promoted item 6) would then correctly refuse for not being one `identityGroups` ever offered.
        var signatureByAccount: [String: String] = [:]
        /// Extra, non-primary addresses per account, listed after the primary (GRE-512 Task 5 fix 1), so
        /// a test can send from an alias and see its From reach the wire.
        var aliasesByAccount: [String: [SendAsIdentity]] = [:]
        func addresses(accountId: String) async throws -> [SendAsIdentity] {
            requested.append(accountId)
            if emptyForAccounts.contains(accountId) { return [] }
            return [SendAsIdentity(email: accountId == MultiAccountComposeTests.b
                                   ? MultiAccountComposeTests.bEmail : MultiAccountComposeTests.aEmail,
                                   signatureHTML: signatureByAccount[accountId], isPrimary: true)]
                + (aliasesByAccount[accountId] ?? [])
        }
    }

    // MARK: fixture

    /// Both accounts, each with an address, each holding `M` in `T` with its own body. B's copy is
    /// addressed to B and to A, which is what the reply-all test needs. `aFirst` decides sidebar order.
    private func twoAccountStore(aFirst: Bool = true) async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertAccount(Account(id: Self.a, email: Self.aEmail, sortIndex: aFirst ? 0 : 1))
        try await s.upsertAccount(Account(id: Self.b, email: Self.bEmail, sortIndex: aFirst ? 1 : 0))
        for (acct, recipients, body) in [(Self.a, Self.aEmail, "A's body"),
                                         (Self.b, "\(Self.bEmail), \(Self.aEmail)", "B's body")] {
            try await s.upsertLabels([Label(id: "INBOX", name: "INBOX", type: "system", accountId: acct)])
            try await s.upsertThreads([Thread(id: "T", accountId: acct)])
            try await s.upsertMessages([Message(id: "M", threadId: "T", sender: "Jane <jane@x.com>",
                                                toRecipients: recipients, subject: "Hi",
                                                internalDate: Date(timeIntervalSince1970: 1), accountId: acct)])
            try await s.upsertMessageLabels([MessageLabel(messageId: "M", labelId: "INBOX", accountId: acct)])
            try await s.setBody(MessageBody(messageId: "M", html: nil, plain: body, accountId: acct), messageID: "M")
        }
        return s
    }

    /// A draft message `DM` in BOTH accounts, so reopening the second account's draft through the first
    /// account's rows would still find one.
    private func addCollidingDrafts(to s: MailStore) async throws {
        for acct in [Self.a, Self.b] {
            try await s.upsertLabels([Label(id: "DRAFT", name: "Drafts", type: "system", accountId: acct)])
            try await s.upsertThreads([Thread(id: "DT", accountId: acct)])
            try await s.upsertMessages([Message(id: "DM", threadId: "DT", sender: acct == Self.b ? Self.bEmail : Self.aEmail,
                                                toRecipients: "x@y.com", subject: "draft of \(acct)",
                                                accountId: acct)])
            try await s.upsertMessageLabels([MessageLabel(messageId: "DM", labelId: "DRAFT", accountId: acct)])
            try await s.setBody(MessageBody(messageId: "DM", html: nil, plain: "draft body of \(acct)", accountId: acct),
                                messageID: "DM")
        }
    }

    // MARK: tests

    /// Reply, reply-all, forward and forward-as-attachment to the SECOND account's `M` save their draft
    /// under that account, enqueue under it, read its From addresses and its reply context, and delete
    /// the autosave draft under it. Every seam call, not only the enqueue.
    func testRepliesAndForwardsToBSendAndDraftAsB() async throws {
        let intents: [ComposeModel.Intent] = [.reply(parentID: "M", accountId: Self.b),
                                              .replyAll(parentID: "M", accountId: Self.b),
                                              .forward(parentID: "M", accountId: Self.b),
                                              .forwardAsAttachment(parentID: "M", accountId: Self.b)]
        for intent in intents {
            let s = try await twoAccountStore()
            let composing = RecordingComposing()
            let outbox = RecordingOutbox()
            let sendAs = RecordingSendAs()
            let m = await ComposeModel(intent: intent, store: s, composing: composing, outbox: outbox, sendAs: sendAs)
            XCTAssertEqual(m.sendingAccountId, Self.b, "\(intent)")
            if case .forwardAsAttachment = intent {} else {
                XCTAssertTrue(m.body.string.contains("B's body"), "\(intent) quoted the other account's copy")
            }
            m.to = "someone@x.com"
            m.body = NSAttributedString(string: "typed \(intent)")
            await m.saveDraftNow()
            await m.send()
            XCTAssertEqual(m.sendState, .queued, "\(intent)")

            XCTAssertEqual(sendAs.requested, [Self.b], "\(intent) listed another account's From addresses")
            XCTAssertEqual(outbox.enqueues.map(\.accountId), [Self.b], "\(intent) enqueued under the wrong account")
            XCTAssertEqual(composing.calls.filter { $0.name == "saveDraft" }.map(\.accountId), [Self.b], "\(intent)")
            // GRE-512 Task 5: the autosave draft IS the message sent, so nothing is left to delete.
            XCTAssertEqual(composing.calls.filter { $0.name == "deleteDraft" }, [],
                           "\(intent) deleted a draft after sending: \(composing.calls)")
            XCTAssertFalse(composing.calls.isEmpty)
            XCTAssertEqual(Set(composing.calls.map(\.accountId)), [Self.b],
                           "\(intent) made a draft or reply-context call under another account: \(composing.calls)")
        }
    }

    /// Reopening the SECOND account's draft resolves its draft id through that account, autosaves by
    /// UPDATING that draft (never creating a new one) under it, and sends that draft under it. The
    /// first account holds a colliding draft message with its own draft id, so a resolution or send
    /// through the wrong account names the wrong draft.
    func testEditingASecondAccountsDraftStaysInThatAccount() async throws {
        let s = try await twoAccountStore()
        try await addCollidingDrafts(to: s)
        let composing = RecordingComposing()
        composing.draftIDsByAccount = [Self.a: "draft-of-a", Self.b: "draft-of-b"]
        let outbox = RecordingOutbox()
        let m = await ComposeModel(intent: .editDraft(messageID: "DM", accountId: Self.b), store: s,
                                   composing: composing, outbox: outbox, sendAs: RecordingSendAs())
        XCTAssertEqual(m.sendingAccountId, Self.b)
        XCTAssertEqual(m.body.string, "draft body of \(Self.b)")
        XCTAssertEqual(m.draftId, "draft-of-b", "resolved the draft through the other account's listing")

        m.autosaveDelay = .zero
        m.body = NSAttributedString(string: "edited")
        m.scheduleAutosave()
        await m.autosaveTask?.value
        await m.send()
        XCTAssertEqual(m.sendState, .queued)

        XCTAssertEqual(composing.calls.filter { $0.name == "saveDraft" }, [],
                       "editing an existing draft created a new one")
        let updates = composing.calls.filter { $0.name == "updateDraft" }
        XCTAssertFalse(updates.isEmpty, "the autosave never reached the draft")
        XCTAssertEqual(Set(updates.map(\.accountId)), [Self.b])
        XCTAssertEqual(Set(updates.compactMap(\.draftId)), ["draft-of-b"])
        XCTAssertEqual(composing.calls.filter { $0.name == "resolveDraftID" }.map(\.accountId), [Self.b])
        XCTAssertEqual(outbox.enqueues, [RecordingOutbox.Enqueue(kind: "existingDraft", accountId: Self.b,
                                                                 draftId: "draft-of-b")])
        XCTAssertEqual(Set(composing.calls.map(\.accountId)), [Self.b], "\(composing.calls)")
    }

    /// Reply-all from the SECOND account drops that account's OWN address, and keeps the first
    /// account's address, which is an ordinary recipient here. Passing the app-wide address (the first
    /// account's) would do the exact opposite: mail B from B, and silently drop A.
    func testReplyAllFromTheSecondAccountExcludesThatAccountsAddress() async throws {
        let s = try await twoAccountStore()
        let composing = RecordingComposing()
        composing.originalRecipients = [Self.bEmail, Self.aEmail, "carol@z.com"]
        let m = await ComposeModel(intent: .replyAll(parentID: "M", accountId: Self.b), store: s,
                                   composing: composing, outbox: RecordingOutbox(), sendAs: RecordingSendAs())
        XCTAssertEqual(composing.replyContextSelfAddressSets, [[Self.bEmail]])
        XCTAssertEqual(composing.calls.filter { $0.name == "replyContext" }.map(\.accountId), [Self.b])
        XCTAssertFalse(m.cc.contains(Self.bEmail), "reply-all from B kept B's own address: \(m.cc)")
        XCTAssertTrue(m.cc.contains(Self.aEmail), "reply-all from B dropped A, a real recipient: \(m.cc)")
        XCTAssertTrue(m.cc.contains("carol@z.com"))
    }

    /// GRE-518 item 6, Gmail's rule: every address of the SENDING account drops out, its aliases
    /// included. Only that account's, though: A's address is an ordinary recipient of B's mail, and
    /// folding every account's addresses in would silently drop it.
    func testReplyAllDropsTheSendingAccountsAliasesButNotAnotherAccount() async throws {
        let s = try await twoAccountStore()
        let composing = RecordingComposing()
        let alias = "b-alias@second.com"
        composing.originalRecipients = [Self.bEmail, alias, Self.aEmail, "carol@z.com"]
        let sendAs = RecordingSendAs()
        sendAs.aliasesByAccount = [Self.b: [SendAsIdentity(email: alias)]]
        let m = await ComposeModel(intent: .replyAll(parentID: "M", accountId: Self.b), store: s,
                                   composing: composing, outbox: RecordingOutbox(), sendAs: sendAs)
        XCTAssertEqual(composing.replyContextSelfAddressSets, [[Self.bEmail, alias]])
        XCTAssertFalse(m.cc.contains(alias), "an alias of the sending account stayed on the reply: \(m.cc)")
        XCTAssertTrue(m.cc.contains(Self.aEmail), "another account's address is a real recipient: \(m.cc)")
    }

    /// A new message starts from the account being viewed: the scoped account; under All Accounts the
    /// selected message's account; with nothing selected the first account in sidebar order. The
    /// fallback runs on a store where the SECOND account sorts first, so it cannot pass by answering
    /// the migrated account by default. With no account at all there is no answer.
    func testANewMessageStartsFromTheViewedAccount() async throws {
        let s = try await twoAccountStore()
        let c = MailboxCoordinator(store: s, scopeDefaults: .transient())
        await c.start()

        await c.setScope(.account(Self.b))
        XCTAssertEqual(c.newMessageDefaultAccount, Self.b, "scoped to B")

        await c.setScope(.all)
        XCTAssertEqual(c.scopedAccounts, [Self.a, Self.b])
        c.selectFromList([.thread(account: Self.b, id: "T")])
        XCTAssertEqual(c.newMessageDefaultAccount, Self.b, "All Accounts with B's row selected")

        c.selectFromList(Set<MailTarget>())
        XCTAssertEqual(c.newMessageDefaultAccount, Self.a, "All Accounts, nothing selected: first in sidebar order")

        let bFirst = MailboxCoordinator(store: try await twoAccountStore(aFirst: false), scopeDefaults: .transient())
        await bFirst.start()
        XCTAssertEqual(bFirst.newMessageDefaultAccount, Self.b, "first in SIDEBAR order, not the migrated account")

        // A fresh store is seeded with the migrated account by its migration, so remove it.
        let empty = try MailStore()
        try await empty.removeAccount(id: Account.migratedID)
        let none = MailboxCoordinator(store: empty, scopeDefaults: .transient())
        await none.start()
        XCTAssertNil(none.newMessageDefaultAccount, "no account, nothing to send from")

        // The intent the entry points build carries that account through to the compose.
        let composing = RecordingComposing(), outbox = RecordingOutbox(), sendAs = RecordingSendAs()
        await c.setScope(.account(Self.b))
        let account = try XCTUnwrap(c.newMessageDefaultAccount)
        let m = await ComposeModel(intent: .new(to: "x@y.com", accountId: account), store: s,
                                   composing: composing, outbox: outbox, sendAs: sendAs)
        m.subject = "Hello"
        await m.send()
        // B (the sending account's own `identities`) then A (the other account, read for
        // `identityGroups` so a new message's From picker can offer it too -- GRE-512 Task 3).
        XCTAssertEqual(sendAs.requested, [Self.b, Self.a])
        XCTAssertEqual(outbox.enqueues.map(\.accountId), [Self.b])
    }

    /// Send from B with Undo Send on, undo it, then send the kept draft again: both enqueues are under
    /// B. The kept draft comes back through B's Drafts, so the second send is a reopened draft of B's,
    /// with a colliding draft message in A that a wrong-account resolution would pick up instead.
    func testAnUndoneSendRequeuesUnderItsOwnAccount() async throws {
        let s = try await twoAccountStore()
        let composing = RecordingComposing()
        composing.draftIDsByAccount = [Self.a: "draft-of-a", Self.b: "draft-of-b"]
        let outbox = RecordingOutbox()
        let c = MailboxCoordinator(store: s, outbox: outbox, scopeDefaults: .transient())
        await c.start()

        let first = await ComposeModel(intent: .reply(parentID: "M", accountId: Self.b), store: s,
                                       composing: composing, outbox: outbox, sendAs: RecordingSendAs(),
                                       undoSendDelay: 30)
        await first.send()
        XCTAssertEqual(first.sendState, .queued)
        let entry = try XCTUnwrap(first.queuedEntryID)
        await c.afterSend(.init(archiveThreadID: nil, archiveAccountID: nil, entryID: entry,
                                holdSeconds: first.queuedHoldSeconds))
        await c.undoSend(entry)
        XCTAssertEqual(outbox.undone, [entry])

        // Undo keeps the Gmail draft; the next sync brings it into B's Drafts, and the user reopens it.
        try await addCollidingDrafts(to: s)
        let again = await ComposeModel(intent: .editDraft(messageID: "DM", accountId: Self.b), store: s,
                                       composing: composing, outbox: outbox, sendAs: RecordingSendAs(),
                                       undoSendDelay: 30)
        await again.send()
        XCTAssertEqual(again.sendState, .queued)

        XCTAssertEqual(outbox.enqueues.map(\.accountId), [Self.b, Self.b],
                       "a re-sent message left from another account: \(outbox.enqueues)")
        XCTAssertEqual(outbox.enqueues.last?.draftId, "draft-of-b")
        XCTAssertEqual(Set(composing.calls.map(\.accountId)), [Self.b], "\(composing.calls)")
    }

    /// Reply-all's self-exclusion falls back to the sending account's PRIMARY `sendAs` address when
    /// `Account.email` has not resolved yet, rather than reading empty and excluding nobody. B's own
    /// `email` is nil here (a bare fixture, or one a sync hasn't reached); B's sendAs is still
    /// resolvable and its primary is B's own address, which is what must come off the recipients (Task
    /// 2 review, controller ruling item 1).
    func testReplyAllExcludesThePrimarySendAsAddressWhenTheAccountEmailIsUnresolved() async throws {
        let s = try MailStore()
        try await s.upsertAccount(Account(id: Self.b, email: nil, sortIndex: 0))
        try await s.upsertLabels([Label(id: "INBOX", name: "INBOX", type: "system", accountId: Self.b)])
        try await s.upsertThreads([Thread(id: "T", accountId: Self.b)])
        try await s.upsertMessages([Message(id: "M", threadId: "T", sender: "Jane <jane@x.com>",
                                            toRecipients: "\(Self.bEmail), \(Self.aEmail)", subject: "Hi",
                                            internalDate: Date(timeIntervalSince1970: 1), accountId: Self.b)])
        try await s.upsertMessageLabels([MessageLabel(messageId: "M", labelId: "INBOX", accountId: Self.b)])
        try await s.setBody(MessageBody(messageId: "M", html: nil, plain: "body", accountId: Self.b), messageID: "M")
        let composing = RecordingComposing()
        composing.originalRecipients = [Self.bEmail, Self.aEmail, "carol@z.com"]
        let m = await ComposeModel(intent: .replyAll(parentID: "M", accountId: Self.b), store: s,
                                   composing: composing, outbox: RecordingOutbox(), sendAs: RecordingSendAs())
        XCTAssertEqual(composing.replyContextSelfAddressSets, [[Self.bEmail]],
                       "fell back to something other than the sending account's own primary sendAs address")
        XCTAssertFalse(m.cc.contains(Self.bEmail),
                       "an unresolved account.email excluded nobody, keeping B's own address: \(m.cc)")
        XCTAssertTrue(m.cc.contains(Self.aEmail))
    }

    /// A reply's From picker never offers another account's address (spec 2.4): it collapses to one
    /// group, the receiving account's own.
    func testAReplyOffersOnlyTheReceivingAccountsAddresses() async throws {
        let s = try await twoAccountStore()
        let m = await ComposeModel(intent: .reply(parentID: "M", accountId: Self.b), store: s,
                                   composing: RecordingComposing(), outbox: RecordingOutbox(),
                                   sendAs: RecordingSendAs())
        XCTAssertEqual(m.identityGroups.map(\.accountId), [Self.b])
        XCTAssertEqual(m.identityGroups.first?.identities.map(\.email), [Self.bEmail])
    }

    /// A new message's From picker lists every account, grouped, the sending account first (spec 2.4).
    /// The sending account here, B, sorts SECOND in the store's own sidebar order, so passing requires
    /// actually reordering rather than happening to read the store's own order back.
    func testANewMessageOffersEveryAccountGroupedWithTheSendingAccountFirst() async throws {
        let s = try await twoAccountStore()   // A sortIndex 0, B sortIndex 1
        let m = await ComposeModel(intent: .new(to: "", accountId: Self.b), store: s,
                                   composing: RecordingComposing(), outbox: RecordingOutbox(),
                                   sendAs: RecordingSendAs())
        XCTAssertEqual(m.identityGroups.map(\.accountId), [Self.b, Self.a],
                       "the sending account did not lead: \(m.identityGroups.map(\.accountId))")
        XCTAssertEqual(m.identityGroups.map { $0.identities.map(\.email) }, [[Self.bEmail], [Self.aEmail]])
    }

    /// Choosing another account's address on a NEW message (no draft saved yet) moves the sending
    /// account and the signature that goes with it. Mutation check below: a `selectIdentity` that only
    /// changed `selectedIdentity`, the way it did before accounts spanned the picker, would leave
    /// `sendingAccountId` at B and fail this.
    func testChoosingAnotherAccountsAddressChangesTheSendingAccount() async throws {
        let s = try await twoAccountStore()
        let sendAs = RecordingSendAs()
        // A's own signature, distinct from B's (none), so a stale B signature surviving the switch has
        // something to disagree with.
        sendAs.signatureByAccount[Self.a] = "<div>a sig</div>"
        let m = await ComposeModel(intent: .new(to: "", accountId: Self.b), store: s,
                                   composing: RecordingComposing(), outbox: RecordingOutbox(), sendAs: sendAs)
        // Pulled from `identityGroups`, not built ad hoc: `selectIdentity`'s membership guard
        // (promoted item 6, fix round 1) refuses an identity that is not actually a member of the
        // account's own group.
        let aliasOfA = try XCTUnwrap(m.identityGroups.first { $0.accountId == Self.a }?.identities.first)

        await m.selectIdentity(aliasOfA, accountId: Self.a)

        XCTAssertEqual(m.sendingAccountId, Self.a, "choosing A's address did not move the sending account")
        XCTAssertEqual(m.selectedIdentity, aliasOfA)
        XCTAssertEqual(m.signatureHTML, "<div>a sig</div>", "the signature did not follow the alias")
    }

    /// Switching the From account on an already-SAVED new message moves the draft: create in the new
    /// account, then delete from the old one (never the other order -- see the failure-path test
    /// below), and the eventual send enqueues under the new account only.
    func testSwitchingFromAccountMovesTheSavedDraft() async throws {
        let s = try await twoAccountStore()
        let composing = RecordingComposing()
        let outbox = RecordingOutbox()
        let sendAs = RecordingSendAs()
        let m = await ComposeModel(intent: .new(to: "", accountId: Self.b), store: s,
                                   composing: composing, outbox: outbox, sendAs: sendAs)
        m.to = "someone@x.com"
        m.body = NSAttributedString(string: "typed before switching")
        await m.saveDraftNow()
        XCTAssertEqual(m.draftId, "new-draft")
        XCTAssertEqual(composing.calls.map(\.accountId), [Self.b])

        let aliasOfA = try XCTUnwrap(m.identityGroups.first { $0.accountId == Self.a }?.identities.first)
        composing.nextDraftID = "draft-in-a"
        await m.selectIdentity(aliasOfA, accountId: Self.a)

        XCTAssertEqual(m.sendingAccountId, Self.a)
        XCTAssertEqual(m.draftId, "draft-in-a", "the model kept pointing at the deleted B draft")
        let saveDrafts = composing.calls.filter { $0.name == "saveDraft" }
        XCTAssertEqual(saveDrafts.map(\.accountId), [Self.b, Self.a])
        let deleteDrafts = composing.calls.filter { $0.name == "deleteDraft" }
        XCTAssertEqual(deleteDrafts.map(\.accountId), [Self.b])
        XCTAssertEqual(deleteDrafts.map(\.draftId), ["new-draft"])
        // CREATE (the new account's saveDraft) happened before DELETE (the old account's), which is
        // the whole point of the ordering: index-compare rather than just checking membership.
        let createIndex = try XCTUnwrap(composing.calls.firstIndex { $0.name == "saveDraft" && $0.accountId == Self.a })
        let deleteIndex = try XCTUnwrap(composing.calls.firstIndex { $0.name == "deleteDraft" })
        XCTAssertLessThan(createIndex, deleteIndex, "deleted the old draft before the new one existed")

        m.subject = "Hello"
        await m.send()
        XCTAssertEqual(m.sendState, .queued)
        XCTAssertEqual(outbox.enqueues.map(\.accountId), [Self.a],
                       "sent from another account after switching: \(outbox.enqueues)")
    }

    /// If the CREATE in the new account fails, the old draft and the old sending account are left
    /// exactly as they were, and the failure is surfaced -- never a silent no-op, and never the
    /// delete-then-create order that would have already thrown the old draft away by this point.
    func testAFailedMoveKeepsTheOldDraftAndAccount() async throws {
        let s = try await twoAccountStore()
        let composing = RecordingComposing()
        let outbox = RecordingOutbox()
        let sendAs = RecordingSendAs()
        let m = await ComposeModel(intent: .new(to: "", accountId: Self.b), store: s,
                                   composing: composing, outbox: outbox, sendAs: sendAs)
        m.to = "someone@x.com"
        m.body = NSAttributedString(string: "typed before switching")
        await m.saveDraftNow()
        XCTAssertEqual(m.draftId, "new-draft")

        let aliasOfA = try XCTUnwrap(m.identityGroups.first { $0.accountId == Self.a }?.identities.first)
        composing.saveDraftFailsForAccount = Self.a

        await m.selectIdentity(aliasOfA, accountId: Self.a)

        XCTAssertEqual(m.sendingAccountId, Self.b, "moved the sending account despite the failed create")
        XCTAssertEqual(m.draftId, "new-draft", "stopped pointing at the still-existing B draft")
        XCTAssertEqual(m.selectedIdentity?.email, Self.bEmail, "moved the picker's choice despite the failure")
        XCTAssertTrue(composing.calls.filter { $0.name == "deleteDraft" }.isEmpty,
                     "deleted the old draft even though nothing new was ever created")
        // Surfaced on its own line, NOT as a send failure (GRE-518 item 4): nothing was being sent.
        XCTAssertNotNil(m.moveNotice, "the failure was never surfaced")
        XCTAssertEqual(m.sendState, .editing, "a failed move must not read as a failed send")

        // The old draft is provably still there: sending now still enqueues it under B.
        m.subject = "Hello"
        await m.send()
        XCTAssertEqual(outbox.enqueues.map(\.accountId), [Self.b])
    }

    /// Switching account is an edit like any other (spec 2.4-2.5), so Discard must undo it too: left
    /// switched, a discarded compose would still send from the account the user backed away from.
    /// Not one of the brief's four required tests, but a gap the same change opened, fixed alongside it.
    func testDiscardRevertsAnAccountSwitchToo() async throws {
        let s = try await twoAccountStore()
        let m = await ComposeModel(intent: .new(to: "", accountId: Self.b), store: s,
                                   composing: RecordingComposing(), outbox: RecordingOutbox(),
                                   sendAs: RecordingSendAs())
        let aliasOfA = try XCTUnwrap(m.identityGroups.first { $0.accountId == Self.a }?.identities.first)
        await m.selectIdentity(aliasOfA, accountId: Self.a)
        XCTAssertEqual(m.sendingAccountId, Self.a)

        await m.discardChanges()

        XCTAssertEqual(m.sendingAccountId, Self.b, "Discard left the compose on the account it was about to abandon")
        XCTAssertEqual(m.selectedIdentity?.email, Self.bEmail)
        XCTAssertFalse(m.isDirty)
    }

    // MARK: fix round 1 (C1, C2, I1, I2, I3, promoted item 6)

    /// C1: a switch during an in-flight FIRST autosave (B's `saveDraft` is pending, `draftId` still
    /// nil) must wait for it, not read the nil as "nothing to move" and adopt whatever that save
    /// returns under the account it has since left. `nextDraftIDByAccount` gives the two accounts'
    /// creates distinct ids, so "which draft ended up where" is checkable by id, not by timing.
    func testASwitchWaitsForAnInFlightFirstAutosave() async throws {
        let s = try await twoAccountStore()
        let composing = RecordingComposing()
        composing.nextDraftIDByAccount = [Self.b: "draft-b", Self.a: "draft-a"]
        let gate = SaveGate()
        composing.saveDraftGate = (Self.b, gate)
        let m = await ComposeModel(intent: .new(to: "", accountId: Self.b), store: s,
                                   composing: composing, outbox: RecordingOutbox(), sendAs: RecordingSendAs())
        m.autosaveDelay = .zero
        m.to = "someone@x.com"
        m.body = NSAttributedString(string: "typed before the switch")
        m.scheduleAutosave()   // the FIRST autosave: draftId is nil, then blocks inside saveDraft for B

        guard await waitUntil({ await gate.hasEntered() }) else {
            XCTFail("the autosave never reached saveDraft for B")
            m.autosaveTask?.cancel()
            return
        }
        XCTAssertNil(m.draftId, "the fixture's own premise: the first autosave has not returned yet")

        let aliasOfA = try XCTUnwrap(m.identityGroups.first { $0.accountId == Self.a }?.identities.first)
        let switchTask = Task { await m.selectIdentity(aliasOfA, accountId: Self.a) }
        // Deterministic (fix round 2, item 6), not a fixed sleep: `isMovingAccount` is the switch's
        // very first synchronous statement, before it ever reaches `waitForNoSaveInFlight`, so once
        // this reads true the switch has unquestionably started and (since a save IS in flight) is
        // either already waiting or about to be.
        //
        // Bounded (fix round 3, item 1): if `moveToAccount` ever stopped calling
        // `waitForNoSaveInFlight`, this is exactly the signal that would never arrive, and an
        // unbounded `while` here would hang the test runner (and CI) rather than fail the test.
        guard await waitUntil({ m.isMovingAccount }) else {
            XCTFail("the switch never reached isMovingAccount")
            await gate.release()
            await switchTask.value
            return
        }
        await gate.release()
        await switchTask.value
        await m.autosaveTask?.value

        XCTAssertEqual(m.sendingAccountId, Self.a)
        XCTAssertEqual(m.draftId, "draft-a", "draftId and sendingAccountId disagree after the race")
        for call in composing.calls {
            if call.accountId == Self.a {
                XCTAssertNotEqual(call.draftId, "draft-b", "B's draft id leaked into a call under A: \(call)")
            }
            if call.accountId == Self.b, call.name == "deleteDraft" || call.name == "updateDraft" {
                XCTAssertEqual(call.draftId, "draft-b", "an update/delete under B did not target B's own draft: \(call)")
            }
        }
    }

    /// C2: `send()` refuses while an account switch is still moving a draft, rather than enqueueing
    /// under the OLD account a moment before the move finishes adopting the NEW one.
    func testSendIsRefusedWhileAnAccountSwitchIsMovingADraft() async throws {
        let s = try await twoAccountStore()
        let composing = RecordingComposing()
        composing.nextDraftIDByAccount = [Self.b: "draft-b", Self.a: "draft-a"]
        let createGate = SaveGate()
        composing.saveDraftGate = (Self.a, createGate)   // suspend the CREATE in A this time
        let outbox = RecordingOutbox()
        let m = await ComposeModel(intent: .new(to: "", accountId: Self.b), store: s,
                                   composing: composing, outbox: outbox, sendAs: RecordingSendAs())
        m.to = "someone@x.com"
        m.body = NSAttributedString(string: "typed")
        await m.saveDraftNow()
        XCTAssertEqual(m.draftId, "draft-b")

        let aliasOfA = try XCTUnwrap(m.identityGroups.first { $0.accountId == Self.a }?.identities.first)
        let switchTask = Task { await m.selectIdentity(aliasOfA, accountId: Self.a) }
        guard await waitUntil({ await createGate.hasEntered() }) else {
            XCTFail("the switch never reached the create for A")
            await createGate.release()
            await switchTask.value
            return
        }
        XCTAssertTrue(m.isMovingAccount)

        m.subject = "Hello"
        await m.send()
        XCTAssertEqual(outbox.enqueues, [], "sent while the account switch was still moving the draft")
        XCTAssertEqual(m.sendState, .editing, "send() changed state even though it should have refused")

        await createGate.release()
        await switchTask.value
        XCTAssertFalse(m.isMovingAccount)
        XCTAssertEqual(m.sendingAccountId, Self.a)

        await m.send()
        XCTAssertEqual(m.sendState, .queued)
        XCTAssertEqual(outbox.enqueues.map(\.accountId), [Self.a], "the eventual send left from the wrong account")
    }

    /// C2: Discard refuses while an account switch is still moving a draft, so it can never delete the
    /// draft the move is about to adopt or revert the account out from under it. After the move
    /// finishes on its own, exactly one draft exists, in the new account.
    func testDiscardDuringAMoveIsRefusedAndLeavesNoOrphan() async throws {
        let s = try await twoAccountStore()
        let composing = RecordingComposing()
        composing.nextDraftIDByAccount = [Self.b: "draft-b", Self.a: "draft-a"]
        let createGate = SaveGate()
        composing.saveDraftGate = (Self.a, createGate)
        let m = await ComposeModel(intent: .new(to: "", accountId: Self.b), store: s,
                                   composing: composing, outbox: RecordingOutbox(), sendAs: RecordingSendAs())
        m.to = "someone@x.com"
        m.body = NSAttributedString(string: "typed")
        await m.saveDraftNow()
        XCTAssertEqual(m.draftId, "draft-b")

        let aliasOfA = try XCTUnwrap(m.identityGroups.first { $0.accountId == Self.a }?.identities.first)
        let switchTask = Task { await m.selectIdentity(aliasOfA, accountId: Self.a) }
        guard await waitUntil({ await createGate.hasEntered() }) else {
            XCTFail("the switch never reached the create for A")
            await createGate.release()
            await switchTask.value
            return
        }

        await m.discardChanges()

        XCTAssertNotNil(m.draftId, "discard, refused or not, must not clear the still-in-flight draft's id")
        XCTAssertEqual(composing.calls.filter { $0.name == "deleteDraft" }, [],
                       "discard deleted something while the move was still deciding")

        await createGate.release()
        await switchTask.value

        XCTAssertEqual(m.sendingAccountId, Self.a)
        XCTAssertEqual(m.draftId, "draft-a")
        // Exactly one deleteDraft, for B's old draft: no orphan left in either account.
        XCTAssertEqual(composing.calls.filter { $0.name == "deleteDraft" }.map(\.accountId), [Self.b])
    }

    /// C2: a second pick while the first is still moving is refused outright: no second `saveDraft`
    /// call starts before the first move has even finished deciding what to do with its own.
    func testASecondPickDuringAMoveIsRefused() async throws {
        let s = try await twoAccountStore()
        let composing = RecordingComposing()
        composing.nextDraftIDByAccount = [Self.b: "draft-b", Self.a: "draft-a"]
        let createGate = SaveGate()
        composing.saveDraftGate = (Self.a, createGate)
        let m = await ComposeModel(intent: .new(to: "", accountId: Self.b), store: s,
                                   composing: composing, outbox: RecordingOutbox(), sendAs: RecordingSendAs())
        m.to = "someone@x.com"
        m.body = NSAttributedString(string: "typed")
        await m.saveDraftNow()

        let aliasOfA = try XCTUnwrap(m.identityGroups.first { $0.accountId == Self.a }?.identities.first)
        let firstSwitch = Task { await m.selectIdentity(aliasOfA, accountId: Self.a) }
        // BOTH signals (fix round 2, item 2): `isMovingAccount` alone only proves `moveToAccount` has
        // started, not that its `saveDraft` call for A has actually landed -- `RecordingComposing` is
        // not MainActor-isolated, so its `calls.append` can run on a different executor and land AFTER
        // this poll observes `isMovingAccount == true`. Waiting for `createGate.hasEntered()` too
        // guarantees the append already happened (it runs strictly before that same call awaits the
        // gate), so the `saveCallsBefore` snapshot below cannot be taken too early and mistake the
        // FIRST switch's own, legitimate call for a second one.
        guard await waitUntil({
            let entered = await createGate.hasEntered()
            return m.isMovingAccount && entered
        }) else {
            XCTFail("the first switch never reached the create for A")
            await createGate.release()
            await firstSwitch.value
            return
        }

        let saveCallsBefore = composing.calls.filter { $0.name == "saveDraft" }.count
        // Fired as its own Task and never awaited directly here (fix round 2, item 5): with the guard
        // intact this refuses instantly; a regression would start a SECOND create against the same
        // gate, and `SaveGate` now holds more than one waiter, so releasing below resolves either case
        // instead of hanging the whole test the way a bare `await` of this call once did (the round-1
        // mutation check for this guard timed out the test runner rather than failing an assertion).
        let secondPick = Task { await m.selectIdentity(aliasOfA, accountId: Self.a) }
        // Bounded, not indefinite: `RecordingComposing.saveDraft` records its call BEFORE it ever
        // awaits the gate, so a regression's second call shows up here well within this window --
        // the assertion right after is what actually catches it, this loop only avoids a fixed guess.
        for _ in 0..<50 {
            if composing.calls.filter({ $0.name == "saveDraft" }).count != saveCallsBefore { break }
            try? await Task.sleep(for: .milliseconds(1))
        }
        XCTAssertEqual(composing.calls.filter { $0.name == "saveDraft" }.count, saveCallsBefore,
                       "a second pick during a move made its own saveDraft call")

        await createGate.release()
        await firstSwitch.value
        await secondPick.value
        XCTAssertEqual(m.sendingAccountId, Self.a)
    }

    /// I1: an edit typed WHILE the move's create round trip is in flight must still be dirty
    /// afterward, and the next save must actually reach the new account's draft -- not be silently
    /// skipped because `lastSaved` was taken (wrongly) after the await, already including the edit.
    func testAnEditDuringAMoveIsStillDirtyAfterwardAndGetsAutosaved() async throws {
        let s = try await twoAccountStore()
        let composing = RecordingComposing()
        composing.nextDraftIDByAccount = [Self.b: "draft-b", Self.a: "draft-a"]
        let createGate = SaveGate()
        composing.saveDraftGate = (Self.a, createGate)
        let m = await ComposeModel(intent: .new(to: "", accountId: Self.b), store: s,
                                   composing: composing, outbox: RecordingOutbox(), sendAs: RecordingSendAs())
        m.to = "someone@x.com"
        m.body = NSAttributedString(string: "typed before switching")
        await m.saveDraftNow()
        XCTAssertEqual(m.draftId, "draft-b")

        let aliasOfA = try XCTUnwrap(m.identityGroups.first { $0.accountId == Self.a }?.identities.first)
        let switchTask = Task { await m.selectIdentity(aliasOfA, accountId: Self.a) }
        guard await waitUntil({ await createGate.hasEntered() }) else {
            XCTFail("the switch never reached the create for A")
            await createGate.release()
            await switchTask.value
            return
        }

        m.subject = "edited during the move"   // typed WHILE the create round trip is in flight

        await createGate.release()
        await switchTask.value
        XCTAssertEqual(m.sendingAccountId, Self.a)

        await m.saveDraftNow()
        let updatesUnderA = composing.calls.filter { $0.name == "updateDraft" && $0.accountId == Self.a }
        XCTAssertFalse(updatesUnderA.isEmpty,
                       "the edit typed during the move was marked already-saved and never written")
    }

    /// I2: Discard after a switch, back to an account whose OWN sendAs list came back empty, must not
    /// leave the abandoned account's identity selected. It falls back to that account's own default
    /// (nil here, since its list is empty), never a foreign one.
    func testDiscardAfterASwitchFallsBackWhenTheOriginalAccountHasNoIdentities() async throws {
        let s = try await twoAccountStore()
        let sendAs = RecordingSendAs()
        sendAs.emptyForAccounts = [Self.b]   // the ORIGINAL account's own sendAs list is empty/unreadable
        let m = await ComposeModel(intent: .new(to: "", accountId: Self.b), store: s,
                                   composing: RecordingComposing(), outbox: RecordingOutbox(), sendAs: sendAs)
        XCTAssertNil(m.selectedIdentity, "nothing to choose when B's own list is empty")

        let aliasOfA = try XCTUnwrap(m.identityGroups.first { $0.accountId == Self.a }?.identities.first)
        await m.selectIdentity(aliasOfA, accountId: Self.a)
        XCTAssertEqual(m.sendingAccountId, Self.a)

        await m.discardChanges()

        XCTAssertEqual(m.sendingAccountId, Self.b, "Discard did not revert the account")
        XCTAssertNil(m.selectedIdentity, "left A's identity selected after reverting to an account with none")
        XCTAssertNil(m.signatureHTML)
    }

    /// I3: a reply's refusal to switch account was untested until now. Choosing an identity in another
    /// account on a reply must leave `sendingAccountId` exactly where it was, make no seam call at
    /// all, and the eventual send must still enqueue under the receiving account.
    ///
    /// `aliasOfA` is A's REAL primary address, exactly what `RecordingSendAs.addresses(A)` would
    /// return, not a bogus placeholder -- realistic input, in case a future picker somehow constructed
    /// one from stale state.
    ///
    /// **Reworded, fix round 2, item 7: this test does NOT isolate either guard that refuses it.** A
    /// reply's own `identityGroups` never contains an A group at all, so promoted item 6's membership
    /// check alone already refuses this call, with or without the `.new`-only guard beside it.
    /// Mutation-checking by removing only the `.new` guard leaves this test PASSING (confirmed in the
    /// fix-round-1 report) -- that is a real finding about the two guards overlapping, not a defect in
    /// either. Proving the `.new` guard's own, independent necessity needs both guards removed
    /// together; that is a separate mutation check, not something this one test can show on its own.
    func testAReplyRefusesToSwitchAccountOnAPick() async throws {
        let s = try await twoAccountStore()
        let composing = RecordingComposing()
        let outbox = RecordingOutbox()
        let m = await ComposeModel(intent: .reply(parentID: "M", accountId: Self.b), store: s,
                                   composing: composing, outbox: outbox, sendAs: RecordingSendAs())
        let aliasOfA = SendAsIdentity(email: Self.aEmail, isPrimary: true)
        let callsBefore = composing.calls.count

        await m.selectIdentity(aliasOfA, accountId: Self.a)

        XCTAssertEqual(m.sendingAccountId, Self.b, "a reply switched account on a pick")
        XCTAssertEqual(composing.calls.count, callsBefore, "a refused pick still made a seam call")

        m.to = "someone@x.com"
        await m.send()
        XCTAssertEqual(outbox.enqueues.map(\.accountId), [Self.b])
    }

    /// Promoted item 6: a wrong-From guard, the CROSS-account case. `selectIdentity` must refuse an
    /// identity that is not a member of the account it names, even for a NEW message where switching
    /// accounts is otherwise allowed -- a stale identity object, or one that was never offered for
    /// that account at all.
    func testSelectIdentityRefusesAnIdentityNotInThatAccountsGroup() async throws {
        let s = try await twoAccountStore()
        let composing = RecordingComposing()
        let m = await ComposeModel(intent: .new(to: "", accountId: Self.b), store: s,
                                   composing: composing, outbox: RecordingOutbox(), sendAs: RecordingSendAs())
        let bogus = SendAsIdentity(email: "nobody@nowhere.com", isPrimary: true)

        await m.selectIdentity(bogus, accountId: Self.a)

        XCTAssertEqual(m.sendingAccountId, Self.b, "accepted an identity that was never offered for A")
        XCTAssertTrue(composing.calls.isEmpty)
    }

    /// Promoted item 6, the SAME-account case (fix round 2, item 8): the membership guard runs before
    /// the same-account/cross-account branch in `selectIdentity`, so it must refuse a non-member
    /// identity there too, not only when the named account differs from the one already sending.
    /// Without this half, a caller could hand the current account a fabricated identity (say, one
    /// carrying a signature no address on the account actually has) and have it accepted outright.
    func testSelectIdentityRefusesANonMemberIdentityForTheSameAccountToo() async throws {
        let s = try await twoAccountStore()
        let composing = RecordingComposing()
        let m = await ComposeModel(intent: .new(to: "", accountId: Self.b), store: s,
                                   composing: composing, outbox: RecordingOutbox(), sendAs: RecordingSendAs())
        let originalIdentity = m.selectedIdentity
        let bogus = SendAsIdentity(email: "nobody@nowhere.com", signatureHTML: "<div>fake</div>", isPrimary: true)

        await m.selectIdentity(bogus, accountId: Self.b)   // SAME account as sendingAccountId

        XCTAssertEqual(m.selectedIdentity, originalIdentity, "accepted an identity B never actually offered")
        XCTAssertEqual(m.sendingAccountId, Self.b)
        XCTAssertTrue(composing.calls.isEmpty)
    }

    // MARK: fix round 2

    /// Item 1: the C1 backstop in `saveDraftNow` (captured `savingAccountId`, delete-instead-of-adopt)
    /// IS reachable -- correcting the round-1 report's "unreachable" claim, which tested only the
    /// scenario where a draft already existed before the switch. This is the OTHER one: a brand new
    /// message with NO draft yet switches account instantly (no await in `moveToAccount`'s no-draft
    /// branch, so `isMovingAccount` clears again right away); a plain autosave then starts UNDER THE
    /// NEW account (no switch involved any more); while that create is in flight, the user Cancels and
    /// Discards -- `discardChanges` is not refused (no move is running to refuse it), sees `draftId`
    /// still nil, deletes nothing, and reverts the account back. The stalled create then returns with
    /// `sendingAccountId` no longer equal to the account it was made under: the backstop must delete
    /// it under the account it was actually created in, never adopt it.
    ///
    /// **Important interaction with item 3, below, worth stating plainly.** As the controller described
    /// it, `discardChanges` races ahead of the in-flight create because it does not yet wait for one.
    /// This SAME round also fixes that (item 3): `discardChanges` now calls `waitForNoSaveInFlight`
    /// too. Once both fixes exist together, `discardChanges` no longer races ahead at all -- it waits
    /// for the create, which (finding `sendingAccountId` still A, since Discard has not reverted it
    /// yet) adopts normally, and `discardChanges` then deletes that adopted draft itself once it
    /// resumes. So with item 3 ALSO in place, this test does not exercise the backstop's own
    /// mismatch branch -- it exercises `discardChanges`'s ordinary cleanup instead, and passes either
    /// way. The mutation checks in the report isolate each protection: removing item 3's wait alone
    /// (backstop intact) reproduces the controller's exact scenario and IS caught by the backstop;
    /// removing both reproduces the original orphan bug with nothing catching it.
    func testDiscardAfterAnInstantSwitchNeverOrphansTheLateAutosave() async throws {
        let s = try await twoAccountStore()
        let composing = RecordingComposing()
        composing.nextDraftIDByAccount = [Self.a: "draft-a"]
        let gate = SaveGate()
        composing.saveDraftGate = (Self.a, gate)
        let m = await ComposeModel(intent: .new(to: "", accountId: Self.b), store: s,
                                   composing: composing, outbox: RecordingOutbox(), sendAs: RecordingSendAs())
        let aliasOfA = try XCTUnwrap(m.identityGroups.first { $0.accountId == Self.a }?.identities.first)

        // No draft yet: this switch finishes synchronously, with no await at all.
        await m.selectIdentity(aliasOfA, accountId: Self.a)
        XCTAssertEqual(m.sendingAccountId, Self.a)
        XCTAssertFalse(m.isMovingAccount, "the switch already finished; what follows is a plain autosave, not a move")

        m.autosaveDelay = .zero
        m.to = "someone@x.com"
        m.body = NSAttributedString(string: "typed after switching")
        m.scheduleAutosave()   // saveDraftNow(accountId: A) starts, then blocks inside saveDraft for A

        guard await waitUntil({ await gate.hasEntered() }) else {
            XCTFail("the autosave never reached saveDraft for A")
            m.autosaveTask?.cancel()
            return
        }
        XCTAssertNil(m.draftId, "the fixture's own premise: the create has not returned yet")

        // Cancel then Discard: fired as its own Task (not awaited directly here), because
        // `discardChanges` now waits for this exact in-flight save (item 3) rather than racing ahead
        // of it.
        let discardTask = Task { await m.discardChanges() }
        // Bounded (fix round 3, item 1): if `discardChanges` ever stopped calling
        // `waitForNoSaveInFlight`, `pendingSaveWaiters` would never become nonzero, and an unbounded
        // `while` here would hang the test runner rather than fail the test.
        guard await waitUntil({ m.pendingSaveWaiters != 0 }) else {
            XCTFail("discardChanges never registered as a save waiter")
            await gate.release()
            await discardTask.value
            await m.autosaveTask?.value
            return
        }

        await gate.release()
        await discardTask.value
        await m.autosaveTask?.value

        XCTAssertNil(m.draftId, "the late-arriving create was never cleaned up")
        XCTAssertEqual(m.sendingAccountId, Self.b, "Discard did not revert the account")
        // Exactly one deleteDraft, under A -- whichever mechanism performed it: the account-mismatch
        // backstop in `saveDraftNow` (had the account already reverted by the time the create
        // returned) or `discardChanges`'s own cleanup (as here, since it had not yet).
        XCTAssertEqual(composing.calls.filter { $0.name == "deleteDraft" }.map(\.accountId), [Self.a],
                       "the orphaned A draft was never deleted")
    }

    /// Promoted item 3: a FIRST autosave create in flight, with no account switch involved at all,
    /// must be waited for before Discard acts -- otherwise Discard sees `draftId` still nil, deletes
    /// nothing, and the create then lands afterward and adopts itself as an orphan.
    func testDiscardWaitsForAnInFlightFirstAutosaveEvenWithoutASwitch() async throws {
        let s = try await twoAccountStore()
        let composing = RecordingComposing()
        composing.nextDraftIDByAccount = [Self.b: "draft-b"]
        let gate = SaveGate()
        composing.saveDraftGate = (Self.b, gate)
        let m = await ComposeModel(intent: .new(to: "", accountId: Self.b), store: s,
                                   composing: composing, outbox: RecordingOutbox(), sendAs: RecordingSendAs())
        m.autosaveDelay = .zero
        m.to = "someone@x.com"
        m.body = NSAttributedString(string: "typed")
        m.scheduleAutosave()

        guard await waitUntil({ await gate.hasEntered() }) else {
            XCTFail("the autosave never reached saveDraft for B")
            m.autosaveTask?.cancel()
            return
        }
        XCTAssertNil(m.draftId, "the fixture's own premise: the create has not returned yet")

        let discardTask = Task { await m.discardChanges() }
        // Bounded (fix round 3, item 1): see `testDiscardAfterAnInstantSwitchNeverOrphansTheLateAutosave`.
        guard await waitUntil({ m.pendingSaveWaiters != 0 }) else {
            XCTFail("discardChanges never registered as a save waiter")
            await gate.release()
            await discardTask.value
            await m.autosaveTask?.value
            return
        }
        await gate.release()
        await discardTask.value
        await m.autosaveTask?.value

        XCTAssertNil(m.draftId, "the late-arriving create was adopted after Discard had already run")
        XCTAssertEqual(composing.calls.filter { $0.name == "deleteDraft" }.map(\.accountId), [Self.b],
                       "the adopted-then-orphaned draft was never cleaned up")
    }

    /// Promoted item 3: the same race for `send()`. Without waiting, the message sends via the outbox
    /// while `draftId` is still nil, the autosave create then lands and is adopted, and the 280a
    /// work-preservation draft it becomes is never cleaned up -- a live, unsent-looking copy of a
    /// message that has, in fact, already gone out (a second-send risk if it is later reopened).
    /// Without the wait, send() would see no draft, create-and-send a second one, and the late create
    /// would be that orphan.
    func testSendWaitsForAnInFlightFirstAutosaveEvenWithoutASwitch() async throws {
        let s = try await twoAccountStore()
        let composing = RecordingComposing()
        composing.nextDraftIDByAccount = [Self.b: "draft-b"]
        let gate = SaveGate()
        composing.saveDraftGate = (Self.b, gate)
        let outbox = RecordingOutbox()
        let m = await ComposeModel(intent: .new(to: "", accountId: Self.b), store: s,
                                   composing: composing, outbox: outbox, sendAs: RecordingSendAs())
        m.autosaveDelay = .zero
        m.to = "someone@x.com"
        m.subject = "Hello"
        m.body = NSAttributedString(string: "typed")
        m.scheduleAutosave()

        guard await waitUntil({ await gate.hasEntered() }) else {
            XCTFail("the autosave never reached saveDraft for B")
            m.autosaveTask?.cancel()
            return
        }
        XCTAssertNil(m.draftId)

        let sendTask = Task { await m.send() }
        // Bounded (fix round 3, item 1): see `testDiscardAfterAnInstantSwitchNeverOrphansTheLateAutosave`.
        guard await waitUntil({ m.pendingSaveWaiters != 0 }) else {
            XCTFail("send() never registered as a save waiter")
            await gate.release()
            await sendTask.value
            await m.autosaveTask?.value
            return
        }
        await gate.release()
        await sendTask.value
        await m.autosaveTask?.value

        // Since GRE-512 Task 5 the create send() waited for is the draft it sends, as itself: one
        // draft, handed to the outbox, nothing to clean up and nothing orphaned.
        XCTAssertEqual(m.sendState, .queued)
        XCTAssertEqual(outbox.enqueues, [.init(kind: "existingDraft", accountId: Self.b, draftId: "draft-b")],
                       "send() did not send the draft whose create it waited for")
        XCTAssertEqual(composing.calls.filter { $0.name == "saveDraft" }.count, 1, "a second draft was created")
        XCTAssertEqual(composing.calls.filter { $0.name == "deleteDraft" }, [])
    }

    /// Item 2: `ComposeCloseGuard`'s Discard closure (Escape / the red button / ⌘W / the confirm
    /// dialog's Discard button, all reaching `discardChangesWaitingForMove`) must WAIT for a move
    /// already in flight and then discard, rather than have the plain `discardChanges()` refuse it and
    /// leave the just-adopted draft behind in the new account.
    func testDiscardWaitingForMoveLeavesNoOrphanAfterACloseDuringAMove() async throws {
        let s = try await twoAccountStore()
        let composing = RecordingComposing()
        composing.nextDraftIDByAccount = [Self.b: "draft-b", Self.a: "draft-a"]
        let createGate = SaveGate()
        composing.saveDraftGate = (Self.a, createGate)
        let m = await ComposeModel(intent: .new(to: "", accountId: Self.b), store: s,
                                   composing: composing, outbox: RecordingOutbox(), sendAs: RecordingSendAs())
        m.to = "someone@x.com"
        m.body = NSAttributedString(string: "typed")
        await m.saveDraftNow()
        XCTAssertEqual(m.draftId, "draft-b")

        let aliasOfA = try XCTUnwrap(m.identityGroups.first { $0.accountId == Self.a }?.identities.first)
        let switchTask = Task { await m.selectIdentity(aliasOfA, accountId: Self.a) }
        guard await waitUntil({ m.isMovingAccount }) else {
            XCTFail("the switch never reached isMovingAccount")
            await createGate.release()
            await switchTask.value
            return
        }

        // What ComposeCloseGuard's Discard button calls -- NOT the plain `discardChanges()` the UI
        // buttons themselves call, which still refuses outright while `isMovingAccount`.
        let discardTask = Task { await m.discardChangesWaitingForMove() }
        // Bounded (fix round 3, item 1): if `discardChangesWaitingForMove` ever stopped calling
        // `waitForNoMove`, `pendingMoveWaiters` would never become nonzero.
        guard await waitUntil({ m.pendingMoveWaiters != 0 }) else {
            XCTFail("discardChangesWaitingForMove never registered as a move waiter")
            await createGate.release()
            await switchTask.value
            await discardTask.value
            return
        }

        await createGate.release()
        await switchTask.value
        await discardTask.value

        XCTAssertNil(m.draftId, "a draft survived the close guard's Discard")
        XCTAssertEqual(m.sendingAccountId, Self.b, "Discard did not revert the account")
        let deletes = composing.calls.filter { $0.name == "deleteDraft" }
        XCTAssertEqual(Set(deletes.map(\.accountId)), [Self.a, Self.b],
                       "expected the old B draft AND the just-adopted A draft both cleaned up: \(deletes)")
    }

    /// Item 2: `ComposeCloseGuard`'s Save closure (`saveDraftWaitingForMove`) must wait for a move
    /// already in flight and then save, so an edit made WHILE the close dialog was waiting on the
    /// move is not lost -- the plain `saveDraftNow()` would have refused it outright and the edit
    /// would never reach the destination account at all.
    func testSaveWaitingForMoveWritesTheLatestEditAfterACloseDuringAMove() async throws {
        let s = try await twoAccountStore()
        let composing = RecordingComposing()
        composing.nextDraftIDByAccount = [Self.b: "draft-b", Self.a: "draft-a"]
        let createGate = SaveGate()
        composing.saveDraftGate = (Self.a, createGate)
        let m = await ComposeModel(intent: .new(to: "", accountId: Self.b), store: s,
                                   composing: composing, outbox: RecordingOutbox(), sendAs: RecordingSendAs())
        m.to = "someone@x.com"
        m.body = NSAttributedString(string: "typed")
        await m.saveDraftNow()
        XCTAssertEqual(m.draftId, "draft-b")

        let aliasOfA = try XCTUnwrap(m.identityGroups.first { $0.accountId == Self.a }?.identities.first)
        let switchTask = Task { await m.selectIdentity(aliasOfA, accountId: Self.a) }
        guard await waitUntil({ m.isMovingAccount }) else {
            XCTFail("the switch never reached isMovingAccount")
            await createGate.release()
            await switchTask.value
            return
        }

        let saveTask = Task { await m.saveDraftWaitingForMove() }
        // Bounded (fix round 3, item 1): see `testDiscardWaitingForMoveLeavesNoOrphanAfterACloseDuringAMove`.
        guard await waitUntil({ m.pendingMoveWaiters != 0 }) else {
            XCTFail("saveDraftWaitingForMove never registered as a move waiter")
            await createGate.release()
            await switchTask.value
            await saveTask.value
            return
        }

        // Edited WHILE the close guard's Save is waiting on the move -- this is the content that must
        // survive.
        m.subject = "edited while the close guard's Save was waiting"

        await createGate.release()
        await switchTask.value
        await saveTask.value

        // NOT `m.isDirty`: that compares against `prefilled` (this compose's ORIGINAL, pre-session
        // content), which never moves once a save succeeds -- see `lastSaved`'s own doc comment for
        // why refreshing it on save would be wrong. Typing always leaves `isDirty` true; what proves
        // the save actually landed is that `updateDraft` was called, and that a SECOND save right
        // after has nothing left to do (matching `lastSaved`, GRE-474's own "collapse two writes into
        // one" contract).
        let updatesUnderA = composing.calls.filter { $0.name == "updateDraft" && $0.accountId == Self.a }
        XCTAssertFalse(updatesUnderA.isEmpty, "the close guard's Save never wrote the edit made while it waited")
        await m.saveDraftNow()
        XCTAssertEqual(composing.calls.filter { $0.name == "updateDraft" && $0.accountId == Self.a }.count,
                       updatesUnderA.count, "a second save found something new, so the first one did not fully land")
    }

    /// Item 2: `finalizeOnClose` (the window's `.onDisappear`, reachable independently of the close
    /// guard's own alert -- e.g. when nothing was dirty enough to raise it) must also wait for a move
    /// in flight before deciding whether to persist.
    func testFinalizeOnCloseWaitsForAMoveThenPersistsTheLatestEdit() async throws {
        let s = try await twoAccountStore()
        let composing = RecordingComposing()
        composing.nextDraftIDByAccount = [Self.b: "draft-b", Self.a: "draft-a"]
        let createGate = SaveGate()
        composing.saveDraftGate = (Self.a, createGate)
        let m = await ComposeModel(intent: .new(to: "", accountId: Self.b), store: s,
                                   composing: composing, outbox: RecordingOutbox(), sendAs: RecordingSendAs())
        m.to = "someone@x.com"
        m.body = NSAttributedString(string: "typed")
        await m.saveDraftNow()
        XCTAssertEqual(m.draftId, "draft-b")

        let aliasOfA = try XCTUnwrap(m.identityGroups.first { $0.accountId == Self.a }?.identities.first)
        let switchTask = Task { await m.selectIdentity(aliasOfA, accountId: Self.a) }
        guard await waitUntil({ m.isMovingAccount }) else {
            XCTFail("the switch never reached isMovingAccount")
            await createGate.release()
            await switchTask.value
            return
        }

        m.subject = "edited before the window closed mid-move"

        let closeTask = Task { await m.finalizeOnClose() }
        // Bounded (fix round 3, item 1): see `testDiscardWaitingForMoveLeavesNoOrphanAfterACloseDuringAMove`.
        guard await waitUntil({ m.pendingMoveWaiters != 0 }) else {
            XCTFail("finalizeOnClose never registered as a move waiter")
            await createGate.release()
            await switchTask.value
            await closeTask.value
            return
        }

        await createGate.release()
        await switchTask.value
        await closeTask.value

        let updatesUnderA = composing.calls.filter { $0.name == "updateDraft" && $0.accountId == Self.a }
        XCTAssertFalse(updatesUnderA.isEmpty, "finalizeOnClose did not wait for the move before saving")
    }

    /// Item 4: `finishMoving`'s followup autosave used to be scheduled while `isMovingAccount` was
    /// still true (the move's trailing old-draft delete was still ahead of it); a short enough delay
    /// let that autosave's own `isMovingAccount` guard refuse it, with nothing left to re-schedule it.
    /// Gate the trailing delete open, edit AFTER the create has already succeeded (so `lastSaved`
    /// genuinely does not cover the edit), and confirm the move's OWN followup autosave -- never a
    /// user-triggered one -- still reaches the new account once the delete (and the move) finishes.
    func testTheFollowupAutosaveAfterASuccessfulMoveIsNotLostToATrailingDelete() async throws {
        let s = try await twoAccountStore()
        let composing = RecordingComposing()
        composing.nextDraftIDByAccount = [Self.b: "draft-b", Self.a: "draft-a"]
        let deleteGate = SaveGate()
        composing.deleteDraftGate = (Self.b, deleteGate)   // the trailing delete of B's old draft
        let m = await ComposeModel(intent: .new(to: "", accountId: Self.b), store: s,
                                   composing: composing, outbox: RecordingOutbox(), sendAs: RecordingSendAs())
        m.autosaveDelay = .zero
        m.to = "someone@x.com"
        m.body = NSAttributedString(string: "typed before switching")
        await m.saveDraftNow()
        XCTAssertEqual(m.draftId, "draft-b")

        let aliasOfA = try XCTUnwrap(m.identityGroups.first { $0.accountId == Self.a }?.identities.first)
        let switchTask = Task { await m.selectIdentity(aliasOfA, accountId: Self.a) }

        // The create has already succeeded (draftId adopted) and the move is now stuck in the
        // trailing delete of B's old draft.
        guard await waitUntil({ await deleteGate.hasEntered() }) else {
            XCTFail("the move never reached the trailing delete for B")
            await deleteGate.release()
            await switchTask.value
            return
        }
        XCTAssertEqual(m.draftId, "draft-a")
        XCTAssertTrue(m.isMovingAccount)

        // Edited WHILE the trailing delete is still in flight -- `lastSaved` already reflects the
        // PRE-edit content (set right after the create succeeded), so this is genuinely new to save.
        m.subject = "edited during the trailing delete"

        await deleteGate.release()
        await switchTask.value
        XCTAssertFalse(m.isMovingAccount)

        // The move's OWN followup autosave (scheduled from `moveToAccount`'s `defer`, never by the
        // user) must still pick this up rather than be refused for having been scheduled too early.
        await m.autosaveTask?.value
        let updatesUnderA = composing.calls.filter { $0.name == "updateDraft" && $0.accountId == Self.a }
        XCTAssertFalse(updatesUnderA.isEmpty,
                       "the move's own followup autosave was scheduled too early and refused")
    }

    /// Fix round 3, item 5: `send()` cancels the autosave timer as soon as it commits (`sendState =
    /// .sending`, before the outbox round trip), and `saveDraftNow()` itself refuses once
    /// `isSendCommitted` is true -- two layers against an autosave that starts DURING a slow
    /// `outbox.enqueue` (large attachments, a slow network) creating a draft `send()` has already
    /// stopped watching for. Without either layer, that draft is an orphan: a live-looking copy of a
    /// message that has, by the time the write lands, already gone out -- a second-send risk if it is
    /// ever reopened. This gates `enqueue` itself, schedules an autosave the way an edit would while it
    /// is stuck there, and checks nothing was created.
    func testAnAutosaveTriggeredDuringASlowEnqueueCreatesNoDraft() async throws {
        let s = try await twoAccountStore()
        let composing = RecordingComposing()
        let outbox = RecordingOutbox()
        let enqueueGate = SaveGate()
        outbox.enqueueGate = enqueueGate
        let m = await ComposeModel(intent: .new(to: "", accountId: Self.b), store: s,
                                   composing: composing, outbox: outbox, sendAs: RecordingSendAs())
        m.autosaveDelay = .zero
        m.to = "someone@x.com"
        m.subject = "Hello"
        m.body = NSAttributedString(string: "typed")

        let sendTask = Task { await m.send() }
        guard await waitUntil({ await enqueueGate.hasEntered() }) else {
            XCTFail("send() never reached outbox.enqueue")
            await enqueueGate.release()
            await sendTask.value
            return
        }
        XCTAssertTrue(m.isSendCommitted, "sendState should already be committed once enqueue is reached")

        // Schedule an autosave the same way an edit would, while the enqueue is still stuck on the gate.
        m.scheduleAutosave()
        await m.autosaveTask?.value

        XCTAssertNil(m.draftId, "an autosave during a slow enqueue created a draft send() will never clean up")
        XCTAssertTrue(composing.calls.isEmpty,
                     "saveDraftNow should have refused outright once the send was committed, never reaching MailComposing")

        await enqueueGate.release()
        await sendTask.value

        XCTAssertEqual(m.sendState, .queued)
        XCTAssertEqual(outbox.enqueues.map(\.accountId), [Self.b])
        XCTAssertNil(m.draftId, "a plain new-message send never creates a work-preservation draft to clean up")
        XCTAssertTrue(composing.calls.isEmpty, "a plain new-message send never touches MailComposing at all")
    }

    // MARK: final review (C1-C4, I1)

    /// C1: Edit Draft's final flush FAILS, so nothing may be queued. The outbox sends Gmail's copy of
    /// the draft, so queueing after a failed flush would send the older saved content, not the words
    /// on screen. The send fails visibly, and the text stays in the window.
    func testAFailedEditDraftFlushQueuesNothing() async throws {
        let s = try await twoAccountStore()
        try await addCollidingDrafts(to: s)
        let composing = RecordingComposing()
        composing.draftIDsByAccount = [Self.a: "draft-of-a", Self.b: "draft-of-b"]
        let outbox = RecordingOutbox()
        let m = await ComposeModel(intent: .editDraft(messageID: "DM", accountId: Self.b), store: s,
                                   composing: composing, outbox: outbox, sendAs: RecordingSendAs())
        XCTAssertEqual(m.draftId, "draft-of-b", "precondition: the draft resolved")
        m.body = NSAttributedString(string: "the final words")
        composing.updateDraftFails = true
        await m.send()

        XCTAssertEqual(composing.calls.filter { $0.name == "updateDraft" }.map(\.draftId), ["draft-of-b"],
                       "precondition: the flush was attempted")
        XCTAssertEqual(outbox.enqueues, [], "a failed flush was followed by an enqueue of the older content")
        guard case .failed = m.sendState else { return XCTFail("expected .failed, got \(m.sendState)") }
        XCTAssertFalse(m.isSendCommitted)
        XCTAssertEqual(m.body.string, "the final words", "the text left the window")
    }

    /// C1, the same class through `isDirty`: edit a reopened draft, let it save, then edit back to
    /// the original. `isDirty` is false, but Gmail holds the saved EDIT, so Send must write the
    /// original back before queueing, or it sends words the user took out.
    func testEditingADraftBackToItsOriginalIsFlushedBeforeSending() async throws {
        let s = try await twoAccountStore()
        try await addCollidingDrafts(to: s)
        let composing = RecordingComposing()
        composing.draftIDsByAccount = [Self.a: "draft-of-a", Self.b: "draft-of-b"]
        let outbox = RecordingOutbox()
        let m = await ComposeModel(intent: .editDraft(messageID: "DM", accountId: Self.b), store: s,
                                   composing: composing, outbox: outbox, sendAs: RecordingSendAs())
        let original = m.body
        m.body = NSAttributedString(string: "a sentence I will take out again")
        await m.saveDraftNow()
        m.body = original
        XCTAssertFalse(m.isDirty, "precondition: the screen matches the prefilled draft")
        await m.send()

        XCTAssertEqual(composing.calls.filter { $0.name == "updateDraft" }.count, 2,
                       "Send queued the draft while Gmail still held the edit that was taken out")
        XCTAssertEqual(outbox.enqueues, [RecordingOutbox.Enqueue(kind: "existingDraft", accountId: Self.b,
                                                                 draftId: "draft-of-b")])
    }

    /// C2: a reopened draft whose id cannot be resolved is NEVER saved by creating a new draft (that
    /// is a second copy, and sending it leaves the original behind) and is never sent. The fixture's
    /// FIRST account resolves its own colliding draft, so a resolve through the wrong account would
    /// hand back an id and hide the defect.
    func testAnUnresolvedDraftIsNeverCreatedOrSent() async throws {
        let s = try await twoAccountStore()
        try await addCollidingDrafts(to: s)
        let composing = RecordingComposing()
        composing.draftIDsByAccount = [Self.a: "draft-of-a"]
        let outbox = RecordingOutbox()
        let m = await ComposeModel(intent: .editDraft(messageID: "DM", accountId: Self.b), store: s,
                                   composing: composing, outbox: outbox, sendAs: RecordingSendAs())
        XCTAssertNil(m.draftId)
        XCTAssertEqual(m.draftSaveError, ComposeModel.draftNotFoundMessage, "the window was not told")
        XCTAssertEqual(composing.calls.filter { $0.name == "resolveDraftID" }.map(\.accountId),
                       Array(repeating: Self.b, count: ComposeModel.draftResolveAttempts),
                       "the resolve was not retried, or went through another account")

        m.body = NSAttributedString(string: "edits to a draft that cannot be found")
        await m.saveDraftNow()
        m.autosaveDelay = .milliseconds(1)
        m.scheduleAutosave()
        await m.autosaveTask?.value
        await m.send()
        await m.finalizeOnClose()

        XCTAssertEqual(composing.calls.filter { $0.name == "saveDraft" }, [], "a second draft was created")
        XCTAssertEqual(outbox.enqueues, [])
        XCTAssertEqual(m.sendState, .failed(ComposeModel.draftNotFoundMessage))
        XCTAssertEqual(m.body.string, "edits to a draft that cannot be found")
    }

    /// C2's retry: a resolve that misses twice and then finds the draft opens it normally.
    func testADraftIdIsRetriedBeforeGivingUp() async throws {
        let s = try await twoAccountStore()
        try await addCollidingDrafts(to: s)
        let composing = RecordingComposing()
        composing.draftIDsByAccount = [Self.a: "draft-of-a", Self.b: "draft-of-b"]
        composing.resolveMissesRemaining = ComposeModel.draftResolveAttempts - 1
        let m = await ComposeModel(intent: .editDraft(messageID: "DM", accountId: Self.b), store: s,
                                   composing: composing, outbox: RecordingOutbox(), sendAs: RecordingSendAs())
        XCTAssertEqual(m.draftId, "draft-of-b")
        XCTAssertNil(m.draftSaveError)
    }

    /// C3: a keystroke after an autosave's debounce has ended must not cancel that save's network
    /// call. Cancelled, a create Gmail had accepted came back as a cancellation, `draftId` stayed nil,
    /// and the next autosave created a SECOND draft. The fake throws on cancellation the way
    /// `URLSession` does, or the defect would be invisible here.
    func testAKeystrokeDuringAnAutosaveDoesNotCreateASecondDraft() async throws {
        let composing = RecordingComposing()
        composing.saveDraftHonoursCancellation = true
        let gate = SaveGate()
        composing.saveDraftGate = (Self.a, gate)
        let m = await ComposeModel(intent: .new(to: "", accountId: Self.a), store: try await twoAccountStore(),
                                   composing: composing, outbox: RecordingOutbox(), sendAs: RecordingSendAs())
        m.autosaveDelay = .milliseconds(1)
        m.to = "x@y.com"
        m.body = NSAttributedString(string: "one")
        m.scheduleAutosave()
        guard await waitUntil({ await gate.hasEntered() }) else {
            await gate.release()
            return XCTFail("the first autosave never reached saveDraft")
        }
        m.body = NSAttributedString(string: "one two")
        m.scheduleAutosave()          // the keystroke, while the first create is still in flight
        // The second autosave's debounce ends while the first create is STILL parked, and it must
        // wait for that create rather than be refused by `saveDraftNow`'s in-flight guard, which
        // would drop "two" until some later keystroke.
        guard await waitUntil({ m.pendingSaveWaiters == 1 }) else {
            await gate.release()
            return XCTFail("the second autosave did not wait for the create in flight")
        }
        await gate.release()
        await m.autosaveTask?.value
        guard await waitUntil({ composing.calls.contains { $0.name == "updateDraft" } }) else {
            return XCTFail("the second edit was never saved: \(composing.calls)")
        }

        XCTAssertEqual(composing.calls.filter { $0.name == "saveDraft" }.count, 1, "a second draft was created")
        XCTAssertEqual(m.draftId, "new-draft", "the accepted create was not adopted")
        XCTAssertEqual(composing.calls.filter { $0.name == "updateDraft" }.map(\.draftId), ["new-draft"])
    }

    /// C4, kept for the legs that still delete (a move, discard, close): the move's old copy in A
    /// keeps failing to delete. The send still goes (a leftover is clutter, never a send failure), the
    /// failure is on the notice line and on the list, and closing the window tries it again. The
    /// post-SEND delete this test used to drive no longer exists (GRE-512 Task 5).
    func testAPersistentlyFailingDeleteIsSurfacedAndRetriedOnClose() async throws {
        let composing = RecordingComposing()
        composing.nextDraftIDByAccount = [Self.a: "draft-in-a", Self.b: "draft-in-b"]
        composing.deleteDraftFailures = ["draft-in-a": Int.max]
        let m = await ComposeModel(intent: .new(to: "", accountId: Self.a), store: try await twoAccountStore(),
                                   composing: composing, outbox: RecordingOutbox(), sendAs: RecordingSendAs())
        m.to = "x@y.com"
        m.body = NSAttributedString(string: "hello")
        await m.saveDraftNow()
        let bIdentity = try XCTUnwrap(m.identityGroups.first { $0.accountId == Self.b }?.identities.first)
        await m.selectIdentity(bIdentity, accountId: Self.b)
        XCTAssertEqual(m.sendingAccountId, Self.b, "precondition: the move happened")
        await m.send()

        XCTAssertEqual(m.sendState, .queued, "a failed cleanup must not read as a failed send")
        XCTAssertEqual(m.draftCleanupNotice, ComposeModel.draftCleanupMessage)
        XCTAssertEqual(m.pendingDraftDeleteIDs, ["draft-in-a"])
        let attempts = composing.calls.filter { $0.name == "deleteDraft" }.count

        await m.finalizeOnClose()
        XCTAssertEqual(composing.calls.filter { $0.name == "deleteDraft" }.count, attempts + 1,
                       "closing the window did not try the delete again")
        XCTAssertEqual(m.draftCleanupNotice, ComposeModel.draftCleanupMessage)

        composing.deleteDraftFailures = [:]
        await m.finalizeOnClose()
        XCTAssertEqual(m.pendingDraftDeleteIDs, [])
        XCTAssertNil(m.draftCleanupNotice)
        XCTAssertEqual(Set(composing.calls.filter { $0.name == "deleteDraft" }.map(\.draftId)), ["draft-in-a"],
                       "something other than the move's old copy was deleted: the sent draft, most likely")
    }

    /// C4 on the move: the OLD account's copy fails to delete. It is remembered (in its own account)
    /// and deleted by the retry AFTER the message is queued (GRE-518 item 3).
    ///
    /// This test used to pin the opposite order: the retry ran before the enqueue, so a slow or dead
    /// network made Send wait out a cleanup request (clutter) before the message reached the outbox.
    /// After is still before the message goes out, because a queued message sits in the Undo Send
    /// hold, and the queue path already retried there anyway.
    func testAMovesFailedOldDraftDeleteIsRetriedAfterQueueingNotBefore() async throws {
        let composing = RecordingComposing()
        composing.nextDraftIDByAccount = [Self.a: "draft-in-a", Self.b: "draft-in-b"]
        composing.deleteDraftFailures = ["draft-in-a": 1]
        let outbox = RecordingOutbox()
        let m = await ComposeModel(intent: .new(to: "", accountId: Self.a), store: try await twoAccountStore(),
                                   composing: composing, outbox: outbox, sendAs: RecordingSendAs())
        m.to = "x@y.com"
        m.body = NSAttributedString(string: "hello")
        await m.saveDraftNow()
        let bIdentity = try XCTUnwrap(m.identityGroups.first { $0.accountId == Self.b }?.identities.first)
        await m.selectIdentity(bIdentity, accountId: Self.b)
        XCTAssertEqual(m.sendingAccountId, Self.b, "precondition: the move happened")
        XCTAssertEqual(m.pendingDraftDeleteIDs, ["draft-in-a"])
        XCTAssertEqual(m.draftCleanupNotice, ComposeModel.draftCleanupMessage)

        // Parked at the enqueue, so what is asserted is what happened BEFORE the message was queued.
        let gate = SaveGate()
        outbox.enqueueGate = gate
        let sending = Task { await m.send() }
        guard await waitUntil({ await gate.hasEntered() }) else {
            await gate.release(); await sending.value
            return XCTFail("the send never reached the outbox")
        }
        XCTAssertEqual(composing.calls.filter { $0.name == "deleteDraft" && $0.draftId == "draft-in-a" }.map(\.accountId),
                       [Self.a], "only the move's own attempt: the send must not wait on a cleanup retry")
        XCTAssertEqual(m.pendingDraftDeleteIDs, ["draft-in-a"], "still owed at the moment of queueing")
        await gate.release()
        await sending.value
        XCTAssertEqual(outbox.enqueues.map(\.accountId), [Self.b])
        XCTAssertEqual(composing.calls.filter { $0.name == "deleteDraft" && $0.draftId == "draft-in-a" }.map(\.accountId),
                       [Self.a, Self.a], "retried once queued, in the OLD account")
        XCTAssertEqual(m.pendingDraftDeleteIDs, [])
        XCTAssertNil(m.draftCleanupNotice)
    }

    /// I1: once a send is committed, the From picker is refused by the model itself, not only
    /// disabled by the view: a move after queueing would describe a message no longer this window's.
    func testPickingAnotherAccountAfterSendingIsRefused() async throws {
        let composing = RecordingComposing()
        let m = await ComposeModel(intent: .new(to: "", accountId: Self.a), store: try await twoAccountStore(),
                                   composing: composing, outbox: RecordingOutbox(), sendAs: RecordingSendAs())
        m.to = "x@y.com"
        m.body = NSAttributedString(string: "hello")
        let aIdentity = m.selectedIdentity
        await m.send()
        XCTAssertEqual(m.sendState, .queued)
        let bIdentity = try XCTUnwrap(m.identityGroups.first { $0.accountId == Self.b }?.identities.first)
        await m.selectIdentity(bIdentity, accountId: Self.b)

        XCTAssertEqual(m.sendingAccountId, Self.a, "the account moved after the send was committed")
        XCTAssertEqual(m.selectedIdentity, aIdentity)
    }

    // MARK: GRE-512 Task 5: the autosaved draft is the message sent

    /// A NEW message in the SECOND account (A is the migrated default) that already has an autosaved
    /// draft is sent as that draft: one last update of it in B, then `enqueueExistingDraft` of that
    /// same id in B. Never `enqueue` (which would create a second draft) and never a delete afterwards,
    /// which is the delete whose failure left a live copy of the sent message in Drafts.
    func testANewMessageWithAnAutosavedDraftIsSentAsThatDraft() async throws {
        let composing = RecordingComposing()
        let outbox = RecordingOutbox()
        let sendAs = RecordingSendAs()
        // An ALIAS of B, not its primary: the primary's From is nil on the wire, so only an alias can
        // show the pre-send write dropping or replacing the sender (fix 1, I1).
        let alias = SendAsIdentity(email: "alias@b.example.com", displayName: "B Alias",
                                   signatureHTML: "<p>-- B's signature</p>", isPrimary: false)
        sendAs.aliasesByAccount = [Self.b: [alias]]
        let m = await ComposeModel(intent: .new(to: "", accountId: Self.b), store: try await twoAccountStore(),
                                   composing: composing, outbox: outbox, sendAs: sendAs)
        await m.selectIdentity(alias, accountId: Self.b)
        XCTAssertEqual(m.selectedIdentity, alias, "precondition: the alias is chosen")
        // A display name with a comma: one recipient, not two, as `enqueue` has always sent it.
        m.to = "\"Doe, Jane\" <j@x.com>, x@y.com"
        m.subject = "Hello"
        m.body = NSAttributedString(string: "typed")
        await m.saveDraftNow()
        XCTAssertEqual(m.draftId, "new-draft")
        m.body = NSAttributedString(string: "typed, then more after the last autosave")

        await m.send()

        XCTAssertEqual(m.sendState, .queued)
        XCTAssertEqual(outbox.enqueues, [.init(kind: "existingDraft", accountId: Self.b, draftId: "new-draft")],
                       "not sent as the autosaved draft itself: \(outbox.enqueues)")
        XCTAssertEqual(composing.calls.filter { $0.name == "saveDraft" }.count, 1, "a second draft was created")
        XCTAssertEqual(composing.calls.filter { $0.name == "deleteDraft" }, [], "a draft was deleted after sending")
        // The write just before the send: in B, to that draft, with what goes out (the signature is
        // added at send time and never enters the editor, so its presence proves this is the outgoing
        // body and not an autosave).
        let last = try XCTUnwrap(composing.updates.last)
        XCTAssertEqual(last.draftId, "new-draft")
        XCTAssertEqual(last.accountId, Self.b)
        XCTAssertTrue(last.html?.contains("more after the last autosave") == true, "the final edit was not written")
        XCTAssertTrue(last.html?.contains("B's signature") == true, "the signature was not written: \(last.html ?? "nil")")
        XCTAssertEqual(last.from, "B Alias <alias@b.example.com>", "the chosen alias did not reach the pre-send write")
        XCTAssertEqual(last.to, ["\"Doe, Jane\" <j@x.com>", "x@y.com"],
                       "recipients were not parsed as `enqueue` parses them")
        XCTAssertEqual(outbox.existingDraftSubjects, ["Hello"])
        XCTAssertEqual(outbox.existingDraftThreadIds, [nil])
    }

    /// Reply, reply-all, forward and forward-as-attachment to B's message, each with an autosaved
    /// draft: sent as that draft in B, and the write before it carries exactly what `enqueue` would
    /// have: `Re:`/`Fwd:` subject, In-Reply-To and References for a reply, the reply's thread, and no
    /// thread or threading headers for a forward (a forward starts a new conversation).
    func testRepliesAndForwardsWithAnAutosavedDraftAreSentAsThatDraft() async throws {
        let cases: [(ComposeModel.Intent, subject: String, threadId: String?, inReplyTo: String?, references: [String])] = [
            (.reply(parentID: "M", accountId: Self.b), "Re: Hi", "T", "<M@x>", ["<M@x>"]),
            (.replyAll(parentID: "M", accountId: Self.b), "Re: Hi", "T", "<M@x>", ["<M@x>"]),
            (.forward(parentID: "M", accountId: Self.b), "Fwd: Hi", nil, nil, []),
            (.forwardAsAttachment(parentID: "M", accountId: Self.b), "Fwd: Hi", nil, nil, []),
        ]
        for (intent, subject, threadId, inReplyTo, references) in cases {
            let composing = RecordingComposing()
            let outbox = RecordingOutbox()
            // B's `M` carries a file, so a forward re-attaches it and a forward-as-attachment attaches
            // the whole message as `.eml` (fix 1, I1): both must reach the pre-send write.
            let s = try await twoAccountStore()
            try await s.upsertAttachment(Attachment(id: "att-1", messageId: "M", filename: "report.pdf",
                                                    mimeType: "application/pdf", size: 3, accountId: Self.b))
            let fetch = ComposeModelTests.FakeAttachmentFetch()
            fetch.bytesByID = ["att-1": Data([1, 2, 3])]
            let m = await ComposeModel(intent: intent, store: s, composing: composing, outbox: outbox,
                                       attachmentFetch: fetch, sendAs: RecordingSendAs(),
                                       rawSource: ForwardAsAttachmentTests.FakeRawSource())
            let expectedFiles: [String: Data]
            switch intent {
            case .forward: expectedFiles = ["report.pdf": Data([1, 2, 3])]
            case .forwardAsAttachment:
                expectedFiles = [ForwardedMessageFile.filename(forSubject: "Hi"): ForwardAsAttachmentTests.FakeRawSource.bytes]
            default: expectedFiles = [:]
            }
            XCTAssertEqual(Dictionary(uniqueKeysWithValues: m.attachments.map { ($0.filename, $0.data) }), expectedFiles,
                           "\(intent): fixture premise")
            m.to = "someone@x.com"
            m.body = NSAttributedString(string: "typed \(intent)")
            await m.saveDraftNow()
            XCTAssertEqual(m.draftId, "new-draft", "\(intent)")

            await m.send()

            XCTAssertEqual(m.sendState, .queued, "\(intent)")
            XCTAssertEqual(outbox.enqueues, [.init(kind: "existingDraft", accountId: Self.b, draftId: "new-draft")],
                           "\(intent): \(outbox.enqueues)")
            XCTAssertEqual(composing.calls.filter { $0.name == "deleteDraft" }, [], "\(intent)")
            let last = try XCTUnwrap(composing.updates.last, "\(intent)")
            XCTAssertEqual(last.accountId, Self.b, "\(intent)")
            XCTAssertEqual(last.subject, subject, "\(intent)")
            XCTAssertEqual(last.threadId, threadId, "\(intent)")
            XCTAssertEqual(last.inReplyTo, inReplyTo, "\(intent)")
            XCTAssertEqual(last.references, references, "\(intent)")
            XCTAssertEqual(Dictionary(uniqueKeysWithValues: last.attachments.map { ($0.filename, $0.data) }), expectedFiles,
                           "\(intent): the pre-send write lost or changed the attachments")
            XCTAssertEqual(outbox.existingDraftThreadIds, [threadId], "\(intent)")
            XCTAssertEqual(outbox.existingDraftSubjects, [subject], "\(intent)")
        }
    }

    /// With no draft on the server yet (Send before the first autosave), there is nothing to send as
    /// itself, so it is still create-and-send, in the compose's account, with no draft write at all.
    func testAComposeWithNoDraftStillCreatesAndSends() async throws {
        let composing = RecordingComposing()
        let outbox = RecordingOutbox()
        let m = await ComposeModel(intent: .new(to: "", accountId: Self.b), store: try await twoAccountStore(),
                                   composing: composing, outbox: outbox, sendAs: RecordingSendAs())
        m.to = "x@y.com"
        m.body = NSAttributedString(string: "typed and sent before any autosave")
        await m.send()

        XCTAssertEqual(m.sendState, .queued)
        XCTAssertEqual(outbox.enqueues, [.init(kind: "content", accountId: Self.b)])
        XCTAssertEqual(composing.calls.filter { $0.name == "saveDraft" || $0.name == "updateDraft" }, [])
    }

    /// The write before the send fails (network dropped): the send fails VISIBLY and nothing is queued
    /// (final review C1's rule, now for new messages too). Sending the draft anyway would send the last
    /// autosave, not what is on screen. The text stays, the draft stays, and Send works once the
    /// write does, as that same draft.
    func testAFailedPreSendWriteFailsVisiblyAndQueuesNothing() async throws {
        let composing = RecordingComposing()
        let outbox = RecordingOutbox()
        let m = await ComposeModel(intent: .new(to: "", accountId: Self.b), store: try await twoAccountStore(),
                                   composing: composing, outbox: outbox, sendAs: RecordingSendAs())
        m.to = "x@y.com"
        m.body = NSAttributedString(string: "autosaved")
        await m.saveDraftNow()
        m.body = NSAttributedString(string: "autosaved, then edited")
        composing.updateDraftFails = true

        await m.send()

        guard case .failed = m.sendState else { return XCTFail("the failed write was not surfaced: \(m.sendState)") }
        XCTAssertFalse(m.isSendCommitted)
        XCTAssertEqual(outbox.enqueues, [], "queued despite the failed write")
        XCTAssertEqual(m.body.string, "autosaved, then edited")
        XCTAssertEqual(m.draftId, "new-draft")
        XCTAssertEqual(composing.calls.filter { $0.name == "deleteDraft" }, [])

        composing.updateDraftFails = false
        await m.send()
        XCTAssertEqual(m.sendState, .queued)
        XCTAssertEqual(outbox.enqueues, [.init(kind: "existingDraft", accountId: Self.b, draftId: "new-draft")])
    }

    /// Undo Send: the held entry is taken back, and the draft it would have sent is still there (it
    /// was never deleted), in B. Reopening it from Drafts resolves that same draft id in B, and sending
    /// again sends that same draft: no copy made anywhere along the way.
    ///
    /// What this PROVES: no draft is deleted across send, undo and close; every call is in B; one
    /// `saveDraft` in total, so no copy was made. What it does NOT prove: that the draft Undo left is
    /// the one Edit Draft reopens. `draftIDsByAccount` stubs resolution to hand back `new-draft` for B,
    /// and `RecordingOutbox.undo` only records, so "same id" holds by construction here. That the
    /// outbox's undo keeps the Gmail draft is `SendOutboxTests.testUndoRemovesTheRowAndKeepsTheGmailDraft`.
    func testUndoSendLeavesTheAutosavedDraftToReopenAndResendAsTheSameDraft() async throws {
        let s = try await twoAccountStore()
        try await addCollidingDrafts(to: s)
        let composing = RecordingComposing()
        composing.draftIDsByAccount = [Self.a: "draft-of-a", Self.b: "new-draft"]
        let outbox = RecordingOutbox()
        let m = await ComposeModel(intent: .new(to: "", accountId: Self.b), store: s, composing: composing,
                                   outbox: outbox, sendAs: RecordingSendAs(), undoSendDelay: 5)
        m.to = "x@y.com"
        m.body = NSAttributedString(string: "hello")
        await m.saveDraftNow()
        await m.send()
        XCTAssertEqual(m.sendState, .queued)
        XCTAssertEqual(m.queuedHoldSeconds, 5)
        XCTAssertNotNil(try XCTUnwrap(outbox.holds.first), "the Undo Send hold did not reach the outbox")
        let entry = try XCTUnwrap(m.queuedEntryID)
        let undone = await outbox.undo(id: entry)
        XCTAssertTrue(undone)
        await m.finalizeOnClose()
        XCTAssertEqual(composing.calls.filter { $0.name == "deleteDraft" }, [],
                       "the draft Undo is meant to leave in Drafts was deleted")

        let reopened = await ComposeModel(intent: .editDraft(messageID: "DM", accountId: Self.b), store: s,
                                          composing: composing, outbox: outbox, sendAs: RecordingSendAs())
        XCTAssertEqual(reopened.draftId, "new-draft")
        await reopened.send()
        XCTAssertEqual(reopened.sendState, .queued)
        XCTAssertEqual(outbox.enqueues, [.init(kind: "existingDraft", accountId: Self.b, draftId: "new-draft"),
                                         .init(kind: "existingDraft", accountId: Self.b, draftId: "new-draft")])
        XCTAssertEqual(composing.calls.filter { $0.name == "saveDraft" }.count, 1, "a copy was made somewhere")
    }

    /// Offline: the first pre-send write fails (fix 1, M2). The send fails visibly with nothing queued
    /// and the text kept. Once the network is back, Send goes out as the SAME draft. No delete is
    /// attempted at any point (asserted on the call log, so no delete failure needs injecting), so
    /// none can fail and leave a copy: the only draft that ever existed is the one handed to the outbox.
    func testOfflineSendFailsVisiblyThenRetriesTheSameDraftWithNoDeletes() async throws {
        let composing = RecordingComposing()
        let outbox = RecordingOutbox()
        let m = await ComposeModel(intent: .new(to: "", accountId: Self.b), store: try await twoAccountStore(),
                                   composing: composing, outbox: outbox, sendAs: RecordingSendAs())
        m.to = "x@y.com"
        m.body = NSAttributedString(string: "hello")
        await m.saveDraftNow()
        XCTAssertEqual(m.draftId, "new-draft")

        composing.updateDraftFails = true
        await m.send()
        guard case .failed(let message) = m.sendState else { return XCTFail("offline send not surfaced: \(m.sendState)") }
        XCTAssertEqual(message, ComposeModel.draftFlushFailedMessage)
        XCTAssertEqual(outbox.enqueues, [], "queued while the pre-send write failed")
        XCTAssertEqual(m.body.string, "hello")

        composing.updateDraftFails = false
        await m.send()
        await m.finalizeOnClose()

        XCTAssertEqual(m.sendState, .queued)
        XCTAssertEqual(outbox.enqueues, [.init(kind: "existingDraft", accountId: Self.b, draftId: "new-draft")])
        XCTAssertEqual(composing.calls.filter { $0.name == "saveDraft" }.compactMap(\.draftId), ["new-draft"],
                       "a second draft was created")
        XCTAssertEqual(composing.calls.filter { $0.name == "deleteDraft" }, [], "a delete was attempted")
        XCTAssertEqual(m.pendingDraftDeleteIDs, [])
        XCTAssertNil(m.draftCleanupNotice)
    }

    // MARK: GRE-512 Task 6: a reopened draft keeps its thread and signs exactly once

    /// B's own reply headers for its draft `DM`. A's differ, so a read through the wrong account shows.
    nonisolated static let bHeaders = ThreadingHeaders(inReplyTo: "<M@x>", references: ["<R@x>", "<M@x>"])
    nonisolated static let aHeaders = ThreadingHeaders(inReplyTo: "<A-only@x>", references: ["<A-only@x>"])

    /// `addCollidingDrafts`, then B's `DM` given this plain body (and, optionally, an attachment).
    private func reopenableDraftStore(bPlain: String? = nil, bHTML: String? = nil,
                                      bHasAttachments: Bool = false) async throws -> MailStore {
        let s = try await twoAccountStore()
        try await addCollidingDrafts(to: s)
        if bHasAttachments {
            try await s.upsertMessages([Message(id: "DM", threadId: "DT", sender: Self.bEmail, toRecipients: "x@y.com",
                                                subject: "draft of \(Self.b)", hasAttachments: true, accountId: Self.b)])
        }
        if let bPlain {
            try await s.setBody(MessageBody(messageId: "DM", html: bHTML, plain: bPlain, accountId: Self.b), messageID: "DM")
        }
        return s
    }

    private func reopenB(_ s: MailStore, _ composing: RecordingComposing, outbox: RecordingOutbox = RecordingOutbox(),
                         signature: String? = nil, use: SignatureUse = .always) async -> ComposeModel {
        composing.draftIDsByAccount = [Self.a: "draft-of-a", Self.b: "draft-of-b"]
        let sendAs = RecordingSendAs()
        if let signature { sendAs.signatureByAccount = [Self.b: signature] }
        return await ComposeModel(intent: .editDraft(messageID: "DM", accountId: Self.b), store: s,
                                  composing: composing, outbox: outbox, sendAs: sendAs, signatureUse: use)
    }

    private func occurrences(of needle: String, in haystack: String?) -> Int {
        (haystack ?? "").components(separatedBy: needle).count - 1
    }

    /// Item 1: a reply's autosaves carry the reply's In-Reply-To and References, on the CREATE and on
    /// every UPDATE after it, in B. A forward and a new message carry none, as before.
    func testReplyAutosavesCarryTheReplysHeadersOnCreateAndUpdate() async throws {
        let cases: [(ComposeModel.Intent, ThreadingHeaders)] = [
            (.reply(parentID: "M", accountId: Self.b), ThreadingHeaders(inReplyTo: "<M@x>", references: ["<M@x>"])),
            (.replyAll(parentID: "M", accountId: Self.b), ThreadingHeaders(inReplyTo: "<M@x>", references: ["<M@x>"])),
            (.forward(parentID: "M", accountId: Self.b), .none),
            (.new(to: "", accountId: Self.b), .none),
        ]
        for (intent, expected) in cases {
            let composing = RecordingComposing()
            let m = await ComposeModel(intent: intent, store: try await twoAccountStore(), composing: composing,
                                       outbox: RecordingOutbox(), sendAs: RecordingSendAs())
            m.to = "someone@x.com"
            m.body = NSAttributedString(string: "first")
            await m.saveDraftNow()
            m.body = NSAttributedString(string: "first, then more")
            await m.saveDraftNow()

            let save = try XCTUnwrap(composing.saves.first, "\(intent): nothing was created")
            XCTAssertEqual(save.accountId, Self.b, "\(intent)")
            XCTAssertEqual(ThreadingHeaders(inReplyTo: save.inReplyTo, references: save.references), expected,
                           "\(intent): the create")
            let update = try XCTUnwrap(composing.updates.first, "\(intent): nothing was updated")
            XCTAssertEqual(update.accountId, Self.b, "\(intent)")
            XCTAssertEqual(ThreadingHeaders(inReplyTo: update.inReplyTo, references: update.references), expected,
                           "\(intent): the update")
        }
    }

    /// Item 2: reopening B's reply draft reads ITS headers in B (A holds a colliding draft with other
    /// headers). An autosave after an edit keeps them, the close keeps them, and the send's write
    /// keeps them along with the draft's own thread.
    func testAReopenedReplyDraftKeepsItsHeadersThroughEveryWriteAndTheSend() async throws {
        let s = try await reopenableDraftStore()
        let composing = RecordingComposing()
        composing.threadingHeadersByAccount = [Self.a: Self.aHeaders, Self.b: Self.bHeaders]
        let outbox = RecordingOutbox()
        let m = await reopenB(s, composing, outbox: outbox)
        XCTAssertEqual(composing.calls.filter { $0.name == "threadingHeaders" }.map(\.accountId), [Self.b],
                       "the draft's headers were not read once, in its own account")

        m.body = NSAttributedString(string: "an edit")
        await m.saveDraftNow()
        m.body = NSAttributedString(string: "an edit, and another")
        await m.send()

        XCTAssertEqual(m.sendState, .queued)
        XCTAssertEqual(composing.updates.count, 2, "expected the autosave and the write before sending")
        for (index, update) in composing.updates.enumerated() {
            XCTAssertEqual(update.accountId, Self.b, "write \(index)")
            XCTAssertEqual(update.draftId, "draft-of-b", "write \(index)")
            XCTAssertEqual(ThreadingHeaders(inReplyTo: update.inReplyTo, references: update.references), Self.bHeaders,
                           "write \(index) dropped or replaced the draft's own headers")
            XCTAssertEqual(update.threadId, "DT", "write \(index)")
        }
        XCTAssertEqual(outbox.enqueues, [.init(kind: "existingDraft", accountId: Self.b, draftId: "draft-of-b")])
        XCTAssertEqual(outbox.existingDraftThreadIds, ["DT"])
    }

    /// Item 2, the other two writes: closing the window after an edit, and Discard's write-back of the
    /// pre-session content, both replace Gmail's copy, so both carry the headers.
    func testAReopenedReplyDraftKeepsItsHeadersOnCloseAndOnDiscard() async throws {
        for discard in [false, true] {
            let composing = RecordingComposing()
            composing.threadingHeadersByAccount = [Self.a: Self.aHeaders, Self.b: Self.bHeaders]
            let m = await reopenB(try await reopenableDraftStore(), composing)
            m.body = NSAttributedString(string: "an edit")
            if discard { await m.saveDraftNow(); await m.discardChanges() } else { await m.finalizeOnClose() }

            // Discard: the autosave, then the write-back of the pre-session body, which is the write
            // under test. Without the count, a discard that wrote nothing would pass on the autosave.
            XCTAssertEqual(composing.updates.count, discard ? 2 : 1, "discard \(discard)")
            if discard {
                XCTAssertEqual(composing.updates.last?.text, "draft body of \(Self.b)", "the write-back was not the prefilled body")
            }
            let last = try XCTUnwrap(composing.updates.last, "discard \(discard): nothing was written")
            XCTAssertEqual(last.accountId, Self.b)
            XCTAssertEqual(ThreadingHeaders(inReplyTo: last.inReplyTo, references: last.references), Self.bHeaders,
                           "discard \(discard): the write dropped the draft's headers")
        }
    }

    /// Item 2's failure path: the header read fails twice (the first try and its one retry). Nothing
    /// is blocked: the edited draft is written and sent in its own thread, just without the headers.
    /// A read that fails once and then succeeds keeps them.
    func testAFailedHeaderReadStillSendsInTheDraftsThreadWithoutHeaders() async throws {
        let composing = RecordingComposing()
        composing.threadingHeadersByAccount = [Self.a: Self.aHeaders, Self.b: Self.bHeaders]
        composing.threadingHeaderFailures = Int.max
        let outbox = RecordingOutbox()
        let m = await reopenB(try await reopenableDraftStore(), composing, outbox: outbox)
        XCTAssertEqual(composing.calls.filter { $0.name == "threadingHeaders" }.map(\.accountId),
                       Array(repeating: Self.b, count: ComposeModel.threadingHeaderAttempts))
        XCTAssertNil(m.draftSaveError, "a failed header read must not block the draft")
        m.body = NSAttributedString(string: "edited offline-ish")
        await m.send()

        XCTAssertEqual(m.sendState, .queued)
        let last = try XCTUnwrap(composing.updates.last)
        XCTAssertNil(last.inReplyTo)
        XCTAssertEqual(last.references, [])
        XCTAssertEqual(last.threadId, "DT", "the draft's thread must still go out")
        XCTAssertEqual(outbox.enqueues, [.init(kind: "existingDraft", accountId: Self.b, draftId: "draft-of-b")])
        XCTAssertEqual(outbox.existingDraftThreadIds, ["DT"])

        let retried = RecordingComposing()
        retried.threadingHeadersByAccount = [Self.a: Self.aHeaders, Self.b: Self.bHeaders]
        retried.threadingHeaderFailures = 1
        let r = await reopenB(try await reopenableDraftStore(), retried)
        r.body = NSAttributedString(string: "edited")
        await r.send()
        let written = try XCTUnwrap(retried.updates.last)
        XCTAssertEqual(ThreadingHeaders(inReplyTo: written.inReplyTo, references: written.references), Self.bHeaders,
                       "the one retry did not happen")
    }

    /// Item 3: a reopened draft with an In-Reply-To is a reply for the signature setting; one without
    /// is a new message. Both settings that tell them apart, both ways.
    func testAReopenedDraftUsesTheSignaturePolicyForWhatItIs() async throws {
        let signature = "<div>Signed, B</div>"
        for (headers, use, expected) in [(Self.bHeaders, SignatureUse.repliesOnly, true),
                                         (Self.bHeaders, .newMessagesOnly, false),
                                         (ThreadingHeaders.none, .repliesOnly, false),
                                         (ThreadingHeaders.none, .newMessagesOnly, true)] {
            let composing = RecordingComposing()
            // A's colliding draft is the opposite kind, so reading A's headers flips the answer.
            composing.threadingHeadersByAccount = [Self.a: headers == .none ? Self.aHeaders : .none, Self.b: headers]
            // A body with this app's quote, so a reply's quote is found (fix 1, I1) and only the
            // setting decides.
            let m = await reopenB(try await reopenableDraftStore(bPlain: Self.appReply(typed: "typed", original: "q")),
                                  composing, signature: signature, use: use)
            XCTAssertEqual(m.signatureHTML, signature, "fixture premise")
            XCTAssertEqual(m.includeSignature, expected, "reply: \(headers != .none), setting: \(use)")
        }
    }

    /// GRE-518 item 8 (founder, 2026-09-28: reopened forwards "should just be regular forwards"). A
    /// forward starts a new thread, so it has no In-Reply-To and read as a NEW message for the
    /// signature setting, while a live forward reads as a reply. A "Fwd:"/"Fw:" subject makes a
    /// reopened draft the forward it is. Both settings that tell the two apart, both ways, and the
    /// quote rule (I1) applies to it as it does to any reply.
    func testAReopenedForwardUsesTheSignaturePolicyOfAForward() async throws {
        let signature = "<div>Signed, B</div>"
        for (subject, use, expected) in [("Fwd: Plans", SignatureUse.repliesOnly, true),
                                         ("FW: Plans", .newMessagesOnly, false),
                                         ("Plans", .repliesOnly, false),
                                         ("Plans", .newMessagesOnly, true)] {
            let composing = RecordingComposing()
            composing.threadingHeadersByAccount = [Self.a: .none, Self.b: .none]   // a forward: no In-Reply-To
            let s = try await reopenableDraftStore(bPlain: Self.appReply(typed: "fyi", original: "the original"))
            try await s.upsertMessages([Message(id: "DM", threadId: "DT", sender: Self.bEmail, toRecipients: "x@y.com",
                                                subject: subject, accountId: Self.b)])
            let m = await reopenB(s, composing, signature: signature, use: use)
            XCTAssertEqual(m.includeSignature, expected, "subject \(subject), setting \(use)")
        }
    }

    /// A reopened forward whose quote cannot be found is not signed, as for a reply (I1): the
    /// signature would otherwise go out under the forwarded text.
    ///
    /// The case this protects is a forward whose forwarded text is there but not in this app's quote
    /// shape: Gmail web's "---------- Forwarded message ---------" block. Signed, the signature would go
    /// out under the forwarded message. (It used to use a body with no forwarded text at all, which is
    /// the next test's case and is signed: review 2026-09-28, C2.)
    func testAReopenedForwardWhoseQuoteCannotBeFoundIsNotSigned() async throws {
        let composing = RecordingComposing()
        composing.threadingHeadersByAccount = [Self.a: .none, Self.b: .none]
        let gmailForward = "fyi\n\n---------- Forwarded message ---------\nFrom: Jane <jane@x.com>\nDate: Mon, Sep 1, 2026\nSubject: Plans\n\nthe plans"
        let s = try await reopenableDraftStore(bPlain: gmailForward)
        try await s.upsertMessages([Message(id: "DM", threadId: "DT", sender: Self.bEmail, toRecipients: "x@y.com",
                                            subject: "Fwd: Plans", accountId: Self.b)])
        let m = await reopenB(s, composing, signature: "<div>Signed, B</div>")
        XCTAssertFalse(m.includeSignature)
    }

    /// Review 2026-09-28 (C2): a message written fresh whose subject merely STARTS "FW:" is not a
    /// forward. It has no forwarded text, so the quote rule turned its signature off under every
    /// setting, Always included. Now the new-message setting decides, as it did before item 8.
    func testAFreshMessageWithAnFWSubjectIsNotAForward() async throws {
        for (use, expected) in [(SignatureUse.always, true), (.newMessagesOnly, true), (.repliesOnly, false)] {
            let composing = RecordingComposing()
            composing.threadingHeadersByAccount = [Self.a: .none, Self.b: .none]
            let s = try await reopenableDraftStore(bPlain: "numbers for Q3 attached below")
            try await s.upsertMessages([Message(id: "DM", threadId: "DT", sender: Self.bEmail, toRecipients: "x@y.com",
                                                subject: "FW: budget", accountId: Self.b)])
            let m = await reopenB(s, composing, signature: "<div>Signed, B</div>", use: use)
            XCTAssertEqual(m.includeSignature, expected, "setting \(use)")
        }
    }

    /// Item 4: a reopened draft that does not hold the signature, with the signature on, is sent
    /// signed exactly once, through the same assembly as every send, even with no edit at all.
    func testAReopenedUnsignedDraftIsSentSignedExactlyOnce() async throws {
        let composing = RecordingComposing()
        let outbox = RecordingOutbox()
        let m = await reopenB(try await reopenableDraftStore(bPlain: "just the words"), composing, outbox: outbox,
                              signature: "<div>Lee Wang</div><div>Greenwich Steps</div>")
        XCTAssertTrue(m.includeSignature, "fixture premise: the setting signs it")
        await m.send()

        XCTAssertEqual(m.sendState, .queued)
        let last = try XCTUnwrap(composing.updates.last, "the signature was never written into the draft")
        XCTAssertEqual(last.accountId, Self.b)
        XCTAssertEqual(occurrences(of: "<div>Lee Wang</div><div>Greenwich Steps</div>", in: last.html), 1,
                       last.html ?? "nil")
        XCTAssertEqual(occurrences(of: "Lee Wang", in: last.text), 1, last.text ?? "nil")
        XCTAssertEqual(outbox.enqueues, [.init(kind: "existingDraft", accountId: Self.b, draftId: "draft-of-b")])
    }

    /// Item 4, the Undo Send case, as decided at the final review (M5/M6): the draft holds the
    /// ASSEMBLED message (signature included, as `ComposeAssembly` renders it into the plain part,
    /// with CRLF line ends as it may come back from MIME). It opens with the signature CUT out of the
    /// editor (exactly the signature and the blank line before it) and the signature control ON, and
    /// is sent with the address's signature re-inserted verbatim, exactly once, edited or not.
    func testAReopenedUndoLeftDraftHasItsSignatureCutAndReinserted() async throws {
        let signature = "<div>Lee Wang</div><div>Greenwich Steps</div>"
        let assembled = ComposeAssembly.assemble(typed: OutgoingBody(html: "<div>hello</div>", text: "hello"),
                                                 signatureHTML: signature, quoted: nil).text
        let plain = assembled.replacingOccurrences(of: "\n", with: "\r\n")
        for edited in [false, true] {
            let composing = RecordingComposing()
            let outbox = RecordingOutbox()
            let m = await reopenB(try await reopenableDraftStore(bPlain: plain), composing, outbox: outbox,
                                  signature: signature)
            XCTAssertTrue(m.includeSignature, "edited \(edited): the signature was not taken over by the control")
            XCTAssertEqual(m.body.string, "hello", "edited \(edited): the cut was not exactly the signature")
            XCTAssertFalse(m.isDirty, "the cut counted as an edit")
            if edited { m.body = NSAttributedString(string: "hi there\n" + m.body.string) }
            await m.send()

            XCTAssertEqual(m.sendState, .queued, "edited \(edited)")
            XCTAssertEqual(outbox.enqueues, [.init(kind: "existingDraft", accountId: Self.b, draftId: "draft-of-b")])
            let last = try XCTUnwrap(composing.updates.last, "edited \(edited): the signature was not written")
            XCTAssertEqual(occurrences(of: signature, in: last.html), 1, last.html ?? "nil")
            XCTAssertEqual(occurrences(of: "Lee Wang", in: last.text), 1, last.text ?? "nil")
        }
    }

    /// Item 4, pinned: the body holds an OLDER signature than the address's current one, so detection
    /// (an exact match against what this app assembles) does not fire, and the message goes out with
    /// both: the old one as ordinary text, the current one assembled. The documented outcome, so a
    /// change to it is deliberate.
    func testAChangedSignatureIsNotRecognisedAndTheMessageCarriesBoth() async throws {
        let old = ComposeAssembly.assemble(typed: OutgoingBody(html: "<div>hello</div>", text: "hello"),
                                           signatureHTML: "<div>Old Name</div>", quoted: nil).text
        let composing = RecordingComposing()
        let m = await reopenB(try await reopenableDraftStore(bPlain: old), composing, signature: "<div>New Name</div>")
        XCTAssertTrue(m.includeSignature)
        await m.send()

        let last = try XCTUnwrap(composing.updates.last)
        XCTAssertEqual(occurrences(of: "Old Name", in: last.text), 1)
        XCTAssertEqual(occurrences(of: "New Name", in: last.text), 1)
    }

    /// Item 5: a read-only draft (it has attachments, none on record to load: GRE-545) is unchanged: no header read, no write, sent as
    /// Gmail holds it, even with a signature on.
    func testAReadOnlyDraftIsStillSentAsItStands() async throws {
        let composing = RecordingComposing()
        composing.threadingHeadersByAccount = [Self.a: Self.aHeaders, Self.b: Self.bHeaders]
        let outbox = RecordingOutbox()
        let m = await reopenB(try await reopenableDraftStore(bHasAttachments: true), composing, outbox: outbox,
                              signature: "<div>Signed, B</div>")
        XCTAssertTrue(m.isReadOnlyDraft, "fixture premise")
        XCTAssertFalse(m.includeSignature, "a read-only draft offered a signature it will not send (M1)")
        await m.send()

        XCTAssertEqual(m.sendState, .queued)
        XCTAssertEqual(composing.calls.filter { $0.name == "threadingHeaders" }, [])
        XCTAssertEqual(composing.calls.filter { $0.name == "updateDraft" || $0.name == "saveDraft" }, [])
        XCTAssertEqual(outbox.enqueues, [.init(kind: "existingDraft", accountId: Self.b, draftId: "draft-of-b")])
        XCTAssertEqual(outbox.existingDraftThreadIds, ["DT"])
    }

    // MARK: GRE-512 Task 6 fix 1: sign above the quote, and only when it is safe to

    private static let quotedSender = "Jane <jane@x.com>"
    /// A reply body exactly as this app writes it: typed words, then `quote(...)`'s block.
    private static func appReply(typed: String, original: String) -> String {
        typed + ComposeModel.quote(sender: quotedSender, date: Date(timeIntervalSince1970: 1), plain: original).string
    }

    private func offset(of needle: String, in haystack: String?) -> Int? {
        guard let haystack, let r = haystack.range(of: needle) else { return nil }
        return haystack.distance(from: haystack.startIndex, to: r.lowerBound)
    }

    /// Asserts typed < signature < attribution in both halves of the last write.
    private func assertSignedAboveQuote(_ composing: RecordingComposing, typed: String, signature: String,
                                        file: StaticString = #filePath, line: UInt = #line) throws {
        let last = try XCTUnwrap(composing.updates.last, "nothing was written", file: file, line: line)
        for (half, value) in [("text", last.text), ("html", last.html)] {
            let t = try XCTUnwrap(offset(of: typed, in: value), "\(half): no typed text", file: file, line: line)
            let sgn = try XCTUnwrap(offset(of: signature, in: value), "\(half): no signature", file: file, line: line)
            let q = try XCTUnwrap(offset(of: "wrote:", in: value), "\(half): no attribution", file: file, line: line)
            XCTAssertTrue(t < sgn && sgn < q, "\(half): not typed, signature, quote: \(value ?? "nil")", file: file, line: line)
            XCTAssertEqual(occurrences(of: signature, in: value), 1, half, file: file, line: line)
        }
    }

    /// I1: a reply this app wrote, reopened and sent with the signature on, goes out as a live reply
    /// does: typed, then signature, then the quoted original. Never the signature under the quote.
    func testAReopenedReplySignsAboveItsQuote() async throws {
        let composing = RecordingComposing()
        composing.threadingHeadersByAccount = [Self.a: .none, Self.b: Self.bHeaders]
        let m = await reopenB(try await reopenableDraftStore(bPlain: Self.appReply(typed: "my answer", original: "the question")),
                              composing, signature: "<div>Signed, B</div>")
        XCTAssertTrue(m.includeSignature, "a reopened reply with its quote found signs by the setting")
        await m.send()
        XCTAssertEqual(m.sendState, .queued)
        try assertSignedAboveQuote(composing, typed: "my answer", signature: "Signed, B")
    }

    /// I1: Gmail's own plain reply shape ("On <date> <name> <addr> wrote:" then `>` lines, CRLF) is
    /// found the same way.
    func testAReopenedGmailFormatReplySignsAboveItsQuote() async throws {
        let plain = "Sounds good.\r\n\r\nOn Mon, Sep 22, 2026 at 10:00 AM Jane Doe <jane@x.com> wrote:\r\n> hello\r\n>\r\n> bye\r\n"
        let composing = RecordingComposing()
        composing.threadingHeadersByAccount = [Self.a: .none, Self.b: Self.bHeaders]
        let m = await reopenB(try await reopenableDraftStore(bPlain: plain), composing, signature: "<div>Signed, B</div>")
        XCTAssertTrue(m.includeSignature)
        await m.send()
        try assertSignedAboveQuote(composing, typed: "Sounds good.", signature: "Signed, B")
    }

    /// I1's fallback: a reply whose quote cannot be found for certain (commentary typed between quoted
    /// lines; no quote at all) opens UNSIGNED. A signature under the quote would read as the quoted
    /// person's. The same interleaved text as a NEW message (no In-Reply-To) still signs.
    func testAReopenedReplyWhoseQuoteCannotBeFoundIsNotSigned() async throws {
        let interleaved = "top\n\nOn Sep 1, 2026, Jane <jane@x.com> wrote:\n> a\nmy comment here\n> b"
        // Option B (app/inline-reply-drafts-options.md): a quote with inline answers is FOUND now, so
        // that reply is signed above its quote like any other; a deleted quote still is not.
        for (plain, headers, expected) in [(interleaved, Self.bHeaders, true),
                                           ("a reply with its quote deleted", Self.bHeaders, false),
                                           (interleaved, ThreadingHeaders.none, true)] {
            let composing = RecordingComposing()
            composing.threadingHeadersByAccount = [Self.a: .none, Self.b: headers]
            let m = await reopenB(try await reopenableDraftStore(bPlain: plain), composing, signature: "<div>Signed, B</div>")
            XCTAssertEqual(m.includeSignature, expected, "\(plain.prefix(20)), reply \(headers != .none)")
        }
    }

    /// Option B: a reopened draft answered INLINE gets its quote back: marked from the attribution, so
    /// the editor folds it and the send writes the inline-answer quote (answers visible to recipients).
    func testAReopenedDraftAnsweredInlineGetsItsQuoteBack() async throws {
        let interleaved = "top\n\nOn Sep 1, 2026, Jane <jane@x.com> wrote:\n> a\nmy comment here\n> b"
        let composing = RecordingComposing()
        composing.threadingHeadersByAccount = [Self.a: .none, Self.b: Self.bHeaders]
        let m = await reopenB(try await reopenableDraftStore(bPlain: interleaved), composing)
        let start = try XCTUnwrap(RichTextHTML.quoteStart(in: m.body), "the reopened draft's quote was not found")
        XCTAssertTrue((m.body.string as NSString).substring(from: start).hasPrefix("On Sep 1, 2026"))
        let html = RichTextHTML.html(from: m.body)
        XCTAssertTrue(html.contains("data-fw-inline"), html)
        XCTAssertTrue(html.contains("<div>my comment here</div>"), html)
        XCTAssertTrue(m.quoteStartsFolded)
    }

    /// I1 + I2 + M5: Undo Send's leftover of a REPLY holds typed, signature, quote. The signature is
    /// found above the quote and cut from the typed part only; the quote is untouched, and the send
    /// re-inserts the signature above it, once.
    func testAReopenedUndoLeftReplyHasItsSignatureCutAboveTheQuote() async throws {
        let signature = "<div>Lee Wang</div><div>Greenwich Steps</div>"
        let quote = ComposeModel.quote(sender: Self.quotedSender, date: Date(timeIntervalSince1970: 1), plain: "q").string
        let quotedPart = String(quote.dropFirst(2))   // `quote` marks from its attribution line on
        let plain = ComposeAssembly.assemble(typed: OutgoingBody(html: "<div>hello</div>", text: "hello"),
                                             signatureHTML: signature,
                                             quoted: OutgoingBody(html: "<div>x</div>", text: quotedPart)).text
        let composing = RecordingComposing()
        composing.threadingHeadersByAccount = [Self.a: .none, Self.b: Self.bHeaders]
        let m = await reopenB(try await reopenableDraftStore(bPlain: plain), composing, signature: signature)
        XCTAssertTrue(m.includeSignature)
        XCTAssertEqual(m.body.string, "hello\n\n" + quotedPart, "the cut reached beyond the signature")
        let edited = NSMutableAttributedString(attributedString: m.body)
        edited.insert(NSAttributedString(string: "edited "), at: 0)
        m.body = edited
        await m.send()
        try assertSignedAboveQuote(composing, typed: "edited hello", signature: "Lee Wang")
        XCTAssertEqual(occurrences(of: signature, in: composing.updates.last?.html), 1)
    }

    /// I2: a one-word signature that appears only in the attribution and the quote is not "already
    /// signed": the reply opens signed and goes out with it once, above the quote.
    func testAShortSignatureInTheQuoteOrAttributionIsNotASignature() async throws {
        let plain = "Thanks!" + ComposeModel.quote(sender: "Lee <lee@b.example.com>", date: Date(timeIntervalSince1970: 1),
                                                   plain: "see you then\nLee").string
        let composing = RecordingComposing()
        composing.threadingHeadersByAccount = [Self.a: .none, Self.b: Self.bHeaders]
        let m = await reopenB(try await reopenableDraftStore(bPlain: plain), composing, signature: "<div>Lee</div>")
        XCTAssertTrue(m.includeSignature, "a quoted or attributed \"Lee\" was taken for the signature")
        await m.send()
        let last = try XCTUnwrap(composing.updates.last)
        let text = try XCTUnwrap(last.text)
        let signed = try XCTUnwrap(offset(of: "\nLee\n", in: text), text)
        XCTAssertLessThan(offset(of: "Thanks!", in: text) ?? .max, signed, text)
        XCTAssertLessThan(signed, offset(of: "wrote:", in: text) ?? -1, "the signature is not above the quote: \(text)")
    }

    /// I2: "Hi Lee" at the START of a new-message draft is a greeting, not a "Lee" signature. So is a
    /// multi-line signature found only in the quote: the typed part does not end with it.
    func testASignatureMentionedOutsideTheEndOfTheTypedPartIsNotASignature() async throws {
        for (plain, signature, headers) in [
            ("Hi Lee, see you at noon.", "<div>Lee</div>", ThreadingHeaders.none),
            ("Agreed." + ComposeModel.quote(sender: Self.quotedSender, date: nil, plain: "Lee Wang\nGreenwich Steps").string,
             "<div>Lee Wang</div><div>Greenwich Steps</div>", Self.bHeaders),
        ] {
            let composing = RecordingComposing()
            composing.threadingHeadersByAccount = [Self.a: .none, Self.b: headers]
            let m = await reopenB(try await reopenableDraftStore(bPlain: plain), composing, signature: signature)
            XCTAssertTrue(m.includeSignature, "\(plain.prefix(20)): a mention was taken for the signature")
        }
    }

    /// I2: the anchored match is on a word boundary. The typed part ending with the signature as a
    /// whole word matches (that is how `assemble` leaves it); one ending in a longer word that merely
    /// ends in the same letters does not.
    func testTheSignatureMatchIsAnchoredOnAWordBoundary() {
        XCTAssertTrue(ComposeAssembly.endsWithSignature("Lee", signatureHTML: "<div>Lee</div>"))
        XCTAssertTrue(ComposeAssembly.endsWithSignature("Thanks,\r\n\r\nLee \n", signatureHTML: "<div>Lee</div>"))
        XCTAssertFalse(ComposeAssembly.endsWithSignature("Thanks, CaLee", signatureHTML: "<div>Lee</div>"))
        // Fix 2: the signature starts a line. The end of a sentence is not a signature.
        XCTAssertFalse(ComposeAssembly.endsWithSignature("If in doubt, ask Lee", signatureHTML: "<div>Lee</div>"))
        XCTAssertFalse(ComposeAssembly.endsWithSignature("Thanks to Lee Wang\nGreenwich Steps",
                                                         signatureHTML: "<div>Lee Wang</div><div>Greenwich Steps</div>"))
        XCTAssertTrue(ComposeAssembly.endsWithSignature("Thanks\r\n\r\nLee Wang\r\nGreenwich Steps",
                                                        signatureHTML: "<div>Lee Wang</div><div>Greenwich Steps</div>"))
    }

    /// I2: an empty or whitespace-only signature is never "found" and never added.
    func testAnEmptySignatureIsNeverDetectedNorAdded() async throws {
        XCTAssertFalse(ComposeAssembly.endsWithSignature("anything", signatureHTML: ""))
        XCTAssertFalse(ComposeAssembly.endsWithSignature("", signatureHTML: "<div> </div>"))
        XCTAssertFalse(ComposeAssembly.endsWithSignature("text  \n", signatureHTML: "  \n "))
        let composing = RecordingComposing()
        let m = await reopenB(try await reopenableDraftStore(bPlain: "just words"), composing, signature: "  \n ")
        XCTAssertNil(m.signatureHTML, "a whitespace-only signature was offered")
        m.body = NSAttributedString(string: "just words, edited")
        await m.send()
        XCTAssertEqual(composing.updates.last?.text, "just words, edited", "something was added")
    }

    /// M2 + fix 2: the header read failed, so whether this is a reply is unknown and Gmail's copy may
    /// hold headers a write would strip. It opens unsigned. Switched on by hand and sent UNEDITED, the
    /// headers are read once more; still unreadable, the send FAILS visibly, with nothing written and
    /// nothing queued, rather than drop the signature or the thread silently. Switching Signature off
    /// then sends Gmail's copy as it stands, with no write at all.
    func testASignatureAskedForWithUnknownHeadersFailsVisiblyThenSendsWithSignatureOff() async throws {
        let composing = RecordingComposing()
        composing.threadingHeadersByAccount = [Self.a: Self.aHeaders, Self.b: Self.bHeaders]
        composing.threadingHeaderFailures = Int.max
        let outbox = RecordingOutbox()
        let m = await reopenB(try await reopenableDraftStore(bPlain: Self.appReply(typed: "hi", original: "q")),
                              composing, outbox: outbox, signature: "<div>Signed, B</div>")
        XCTAssertFalse(m.includeSignature, "a draft of unknown kind was auto-signed")
        let readsAtOpen = composing.calls.filter { $0.name == "threadingHeaders" }.count

        m.includeSignature = true
        await m.send()
        XCTAssertEqual(m.sendState, .failed(ComposeModel.threadingUnknownMessage))
        XCTAssertFalse(m.isSendCommitted)
        XCTAssertGreaterThan(composing.calls.filter { $0.name == "threadingHeaders" }.count, readsAtOpen,
                             "the headers were not read again at Send")
        XCTAssertEqual(composing.calls.filter { $0.name == "threadingHeaders" }.map(\.accountId).filter { $0 != Self.b }, [])
        XCTAssertTrue(composing.updates.isEmpty, "a signature-only write stripped the headers Gmail may hold")
        XCTAssertEqual(outbox.enqueues, [], "queued without the signature the user asked for")

        m.includeSignature = false
        await m.send()
        XCTAssertEqual(m.sendState, .queued)
        XCTAssertTrue(composing.updates.isEmpty, "Signature off still made a write")
        XCTAssertEqual(outbox.enqueues, [.init(kind: "existingDraft", accountId: Self.b, draftId: "draft-of-b")])
    }

    /// Fix 2: the headers failed at open but the re-read at Send succeeds, in B: ONE write, carrying
    /// both B's headers and the signature, then the send.
    func testASignatureAskedForWithUnknownHeadersReReadsThemAndWritesBoth() async throws {
        let composing = RecordingComposing()
        composing.threadingHeadersByAccount = [Self.a: Self.aHeaders, Self.b: Self.bHeaders]
        composing.threadingHeaderFailures = ComposeModel.threadingHeaderAttempts   // every read at open fails
        let outbox = RecordingOutbox()
        let m = await reopenB(try await reopenableDraftStore(bPlain: Self.appReply(typed: "hi", original: "q")),
                              composing, outbox: outbox, signature: "<div>Signed, B</div>")
        XCTAssertFalse(m.includeSignature, "fixture premise: the read at open failed")
        m.includeSignature = true
        await m.send()

        XCTAssertEqual(m.sendState, .queued)
        XCTAssertEqual(composing.updates.count, 1)
        let write = try XCTUnwrap(composing.updates.first)
        XCTAssertEqual(write.accountId, Self.b)
        XCTAssertEqual(ThreadingHeaders(inReplyTo: write.inReplyTo, references: write.references), Self.bHeaders,
                       "the re-read headers were not written")
        XCTAssertEqual(occurrences(of: "Signed, B", in: write.html), 1, write.html ?? "nil")
        XCTAssertEqual(outbox.enqueues, [.init(kind: "existingDraft", accountId: Self.b, draftId: "draft-of-b")])
    }

    /// M4: the header read runs ALONGSIDE the draft-id resolve, not after it. The resolve misses
    /// twice (two retry pauses), and the header read has already happened before its last attempt.
    func testTheHeaderReadRunsAlongsideTheDraftIdResolve() async throws {
        let composing = RecordingComposing()
        composing.threadingHeadersByAccount = [Self.a: .none, Self.b: Self.bHeaders]
        composing.resolveMissesRemaining = ComposeModel.draftResolveAttempts - 1
        let m = await reopenB(try await reopenableDraftStore(), composing)
        XCTAssertEqual(m.draftId, "draft-of-b")
        let names = composing.calls.map(\.name)
        let headerRead = try XCTUnwrap(names.firstIndex(of: "threadingHeaders"))
        let lastResolve = try XCTUnwrap(names.lastIndex(of: "resolveDraftID"))
        XCTAssertLessThan(headerRead, lastResolve, "the header read waited for the resolve: \(names)")
    }

    /// M3: a draft whose stored HTML already carries a signature above its quote, Gmail's own
    /// `gmail_signature` block or this identity's signature verbatim, is signed, even when its plain
    /// part does not end with this app's rendering. A `gmail_signature` inside the quote is the quoted
    /// sender's, and does not count.
    func testASignatureInTheStoredHTMLCounts() async throws {
        let signature = "<div>Lee Wang</div><div>Greenwich Steps</div>"
        let plain = "hello\n\nLee Wang\n[image: logo]\nGreenwich Steps"
        for (html, expected) in [
            ("<div>hello</div><div class=\"gmail_signature\" data-smartmail=\"gmail_signature\">Lee Wang</div>", false),
            ("<div>hello</div><div class=\"gmail_quote\"><div class=\"gmail_signature\">Jane</div></div>", true),
        ] {
            let composing = RecordingComposing()
            let m = await reopenB(try await reopenableDraftStore(bPlain: plain, bHTML: html), composing, signature: signature)
            XCTAssertEqual(m.includeSignature, expected, html)
        }
        // This identity's signature verbatim at the end: the draft opens from its HTML (2026-11-04), so
        // its text ends with the signature however the plain part renders it. Cut out and signed at
        // send, once, as an Undo-left draft is.
        let m = await reopenB(try await reopenableDraftStore(bPlain: plain, bHTML: "<div>hello</div><div><br></div>\(signature)"),
                              RecordingComposing(), signature: signature)
        XCTAssertTrue(m.includeSignature)
        XCTAssertFalse(m.body.string.contains("Lee Wang"), "the signature is under the body, not in it too: \(m.body.string)")
    }

    // MARK: GRE-512 final review fix wave (M2, M3, M5/M6, M7, M9)

    /// The founder's rich signature shape: a table of fonts around a remote image.
    private static let richSignature = "<table cellpadding=\"0\"><tr><td><font color=\"#555\">Lee Wang</font><br>"
        + "<font color=\"#999\">Greenwich Steps</font></td><td><img src=\"https://ci3.googleusercontent.com/logo.png\" width=\"48\"></td></tr></table>"

    /// M5 + M9: a live reply from B with a rich signature, then Undo, reopen, edit and send, TWICE,
    /// each reopen fed exactly what the previous send wrote. Every cycle: the signature's HTML is in
    /// the message VERBATIM, exactly once, above the quote; the headers and account hold; and the
    /// plain part has the same blank lines every time (no growth per round trip).
    func testTheUndoLoopKeepsARichSignatureVerbatimAndStable() async throws {
        let sendAs = RecordingSendAs()
        sendAs.signatureByAccount = [Self.b: Self.richSignature]
        let composing = RecordingComposing()
        let live = await ComposeModel(intent: .reply(parentID: "M", accountId: Self.b), store: try await twoAccountStore(),
                                      composing: composing, outbox: RecordingOutbox(), sendAs: sendAs)
        let typed = NSMutableAttributedString(attributedString: live.body)
        typed.insert(NSAttributedString(string: "first words"), at: 0)
        live.body = typed
        await live.saveDraftNow()
        await live.send()
        var written = try XCTUnwrap(composing.updates.last)
        var blankLineRuns: [Int] = []

        for cycle in 1...2 {
            for (label, value) in [("text", written.text), ("html", written.html)] {
                let at = try XCTUnwrap(offset(of: label == "html" ? Self.richSignature : "Lee Wang", in: value),
                                       "cycle \(cycle) \(label): no signature")
                XCTAssertLessThan(at, offset(of: "wrote:", in: value) ?? -1, "cycle \(cycle) \(label): not above the quote")
            }
            XCTAssertEqual(occurrences(of: Self.richSignature, in: written.html), 1, "cycle \(cycle): \(written.html ?? "nil")")
            XCTAssertEqual(occurrences(of: "Lee Wang", in: written.text), 1, "cycle \(cycle)")
            XCTAssertEqual(ThreadingHeaders(inReplyTo: written.inReplyTo, references: written.references),
                           ThreadingHeaders(inReplyTo: "<M@x>", references: ["<M@x>"]), "cycle \(cycle)")
            blankLineRuns.append(occurrences(of: "\n\n", in: written.text))

            let next = RecordingComposing()
            next.threadingHeadersByAccount = [Self.a: .none,
                                              Self.b: ThreadingHeaders(inReplyTo: written.inReplyTo, references: written.references)]
            let m = await reopenB(try await reopenableDraftStore(bPlain: written.text, bHTML: written.html), next,
                                  signature: Self.richSignature)
            XCTAssertTrue(m.includeSignature, "cycle \(cycle): the signature was not taken over")
            XCTAssertFalse(m.body.string.contains("Lee Wang"), "cycle \(cycle): the signature is shown twice: \(m.body.string)")
            let edited = NSMutableAttributedString(attributedString: m.body)
            edited.insert(NSAttributedString(string: "cycle \(cycle) "), at: 0)
            m.body = edited
            await m.send()
            XCTAssertEqual(m.sendState, .queued, "cycle \(cycle)")
            XCTAssertTrue(next.calls.allSatisfy { $0.accountId == Self.b }, "cycle \(cycle): \(next.calls)")
            written = try XCTUnwrap(next.updates.last, "cycle \(cycle): nothing written")
        }
        XCTAssertEqual(occurrences(of: Self.richSignature, in: written.html), 1)
        blankLineRuns.append(occurrences(of: "\n\n", in: written.text))
        XCTAssertEqual(Set(blankLineRuns).count, 1, "the plain part changed shape across round trips: \(blankLineRuns)")
        XCTAssertFalse(written.text?.contains("\n\n\n") == true, "a third blank line: \(written.text ?? "nil")")
    }

    /// M6: a draft whose signature has a line typed BELOW it (an older draft; a reopened one no longer
    /// shows the signature to type under). Detection sees the signature on whole lines, not at the end:
    /// nothing is cut (the P.S. is the user's), it is not signed again, and a second reopen of what was
    /// sent does the same. Never doubled.
    func testALineTypedBelowTheSignatureNeverDoublesIt() async throws {
        let signature = "<div>Lee Wang</div><div>Greenwich Steps</div>"
        var plain = "hello\n\nLee Wang\nGreenwich Steps\n\nP.S. call me"
        for cycle in 1...2 {
            let composing = RecordingComposing()
            let m = await reopenB(try await reopenableDraftStore(bPlain: plain), composing, signature: signature)
            XCTAssertFalse(m.includeSignature, "cycle \(cycle): would sign a draft already signed")
            XCTAssertEqual(m.body.string, plain, "cycle \(cycle): the user's text was cut")
            m.body = NSAttributedString(string: m.body.string + " \(cycle)")
            await m.send()
            let last = try XCTUnwrap(composing.updates.last)
            XCTAssertEqual(occurrences(of: "Lee Wang", in: last.text), 1, "cycle \(cycle)")
            plain = try XCTUnwrap(last.text)
        }
    }

    /// Concern 4 (round 2): an Undo-left draft reopened and sent with NO change is sent as Gmail holds
    /// it, with no write, so its rich formatting, quote HTML and headers are untouched. The skip is
    /// decided before any header re-read, so unreadable headers do not block it either.
    func testAnUnchangedUndoLeftDraftIsSentAsItStandsEvenWithUnknownHeaders() async throws {
        let composing = RecordingComposing()
        composing.threadingHeaderFailures = Int.max
        let outbox = RecordingOutbox()
        let m = await reopenB(try await undoLeftStore(), composing, outbox: outbox, signature: Self.undoSignature)
        XCTAssertTrue(m.includeSignature, "fixture premise: the signature was cut and taken over")
        let readsAtOpen = composing.calls.filter { $0.name == "threadingHeaders" }.count
        await m.send()
        XCTAssertEqual(m.sendState, .queued)
        XCTAssertTrue(composing.updates.isEmpty, "an unchanged Undo-left draft was rewritten")
        XCTAssertEqual(composing.calls.filter { $0.name == "threadingHeaders" }.count, readsAtOpen,
                       "the skip was decided after a header re-read")
        XCTAssertEqual(outbox.enqueues, [.init(kind: "existingDraft", accountId: Self.b, draftId: "draft-of-b")])
    }

    /// M5: Discard on a reopened draft whose signature was cut writes back the draft as Gmail held it,
    /// signature included (text AND html), not the trimmed editor.
    func testDiscardRestoresACutSignature() async throws {
        let signature = "<div>Lee Wang</div><div>Greenwich Steps</div>"
        let original = ComposeAssembly.assemble(typed: OutgoingBody(html: "<div>hello</div>", text: "hello"),
                                                signatureHTML: signature, quoted: nil)
        let composing = RecordingComposing()
        let m = await reopenB(try await reopenableDraftStore(bPlain: original.text, bHTML: original.html), composing,
                              signature: signature)
        XCTAssertEqual(m.body.string, "hello", "fixture premise: the signature was cut")
        m.body = NSAttributedString(string: "hello, edited")
        await m.saveDraftNow()
        await m.discardChanges()
        let back = try XCTUnwrap(composing.updates.last)
        XCTAssertEqual(composing.updates.count, 2)
        XCTAssertEqual(back.text, original.text, "the write-back lost the signature")
        XCTAssertEqual(back.html, original.html)
    }

    /// M2: the HTML verbatim check is anchored at the end, like the plain one. A tag-less signature
    /// in this app's own attribution line is not a signature; at the end (Gmail's `dir="ltr"` wrapper
    /// and a trailing break around it) it is.
    func testTheHTMLSignatureCheckIsAnchoredAtTheEnd() {
        XCTAssertFalse(ComposeAssembly.htmlHoldsSignature(
            "<div>hi</div><div><br></div><div>On Sep 1, 2026, Lee Wang &lt;lee@x.com&gt; wrote:</div><div>&gt; q</div>",
            signatureHTML: "Lee Wang"))
        XCTAssertFalse(ComposeAssembly.htmlHoldsSignature("<div>Lee Wang said hi</div><div>more</div>",
                                                          signatureHTML: "Lee Wang"))
        XCTAssertTrue(ComposeAssembly.htmlHoldsSignature("<div dir=\"ltr\"><div>hi</div><div><br></div>Lee Wang<br></div>",
                                                         signatureHTML: "Lee Wang"))
    }

    /// M3: headers unreadable at open, then the user edits and the autosave writes. The save reads them
    /// once more first: when that works, the write carries them (in B); when it still fails, the edit
    /// is written anyway, without them.
    func testASaveRereadsUnknownHeadersBeforeWriting() async throws {
        for recovers in [true, false] {
            let composing = RecordingComposing()
            composing.threadingHeadersByAccount = [Self.a: Self.aHeaders, Self.b: Self.bHeaders]
            composing.threadingHeaderFailures = recovers ? ComposeModel.threadingHeaderAttempts : Int.max
            let m = await reopenB(try await reopenableDraftStore(), composing)
            m.body = NSAttributedString(string: "an edit")
            await m.saveDraftNow()
            let write = try XCTUnwrap(composing.updates.last, "recovers \(recovers): the edit was not written")
            XCTAssertEqual(write.accountId, Self.b)
            XCTAssertEqual(ThreadingHeaders(inReplyTo: write.inReplyTo, references: write.references),
                           recovers ? Self.bHeaders : .none, "recovers \(recovers)")
            XCTAssertTrue(composing.calls.filter { $0.name == "threadingHeaders" }.allSatisfy { $0.accountId == Self.b })
        }
    }

    /// M7 + concern 5: a send that fails after the window closed reports itself through
    /// `onFailedAfterClose`, with whether the message is in Drafts; one that fails while the window is
    /// open is not reported then (the window shows it), but IS when the window closes on it, since it
    /// may have landed as the window was closing.
    func testASendThatFailsAfterTheWindowClosedIsReported() async throws {
        let composing = RecordingComposing()
        composing.threadingHeaderFailures = Int.max
        let m = await reopenB(try await reopenableDraftStore(bPlain: Self.appReply(typed: "hi", original: "q")),
                              composing, signature: "<div>Signed, B</div>")
        var reported: [(String, Bool)] = []
        m.onFailedAfterClose = { reported.append(($0, $1)) }
        m.includeSignature = true
        await m.send()
        XCTAssertEqual(m.sendState, .failed(ComposeModel.threadingUnknownMessage), "fixture premise")
        XCTAssertTrue(reported.isEmpty, "a failure the open window shows was reported as well")

        await m.finalizeOnClose()
        XCTAssertEqual(reported.map(\.0), [ComposeModel.threadingUnknownMessage],
                       "a failure present when the window closed was not reported")
        await m.send()
        XCTAssertEqual(reported.map(\.0), [ComposeModel.threadingUnknownMessage, ComposeModel.threadingUnknownMessage])
        XCTAssertEqual(reported.map(\.1), [true, true], "the draft is in Drafts")
    }

    /// Round 2 wording: a failed ACCOUNT MOVE is never reported as a message not sent, whether it
    /// was already there when the window closed or lands after: nothing was being sent, and the
    /// draft stays, with its text, in the account it was in.
    func testAFailedMoveIsNotReportedAsANotSentMessage() async throws {
        for closeFirst in [false, true] {
            let composing = RecordingComposing()
            let m = await ComposeModel(intent: .new(to: "", accountId: Self.b), store: try await twoAccountStore(),
                                       composing: composing, outbox: RecordingOutbox(), sendAs: RecordingSendAs())
            var reported: [String] = []
            m.onFailedAfterClose = { message, _ in reported.append(message) }
            m.to = "someone@x.com"
            m.body = NSAttributedString(string: "typed")
            await m.saveDraftNow()
            let aOwn = try XCTUnwrap(m.identityGroups.first { $0.accountId == Self.a }?.identities.first)
            composing.saveDraftFailsForAccount = Self.a
            if closeFirst { await m.finalizeOnClose() }
            await m.selectIdentity(aOwn, accountId: Self.a)
            guard m.moveNotice != nil else { return XCTFail("fixture premise: the move failed") }
            if !closeFirst { await m.finalizeOnClose() }
            XCTAssertEqual(reported, [], "closeFirst \(closeFirst): a failed move was reported as not sent")
        }
    }

    /// GRE-518 item 4: the notice is about the MOVE, so a later move that lands clears it.
    func testAMoveNoticeClearsOnceAMoveLands() async throws {
        let composing = RecordingComposing()
        let m = await ComposeModel(intent: .new(to: "", accountId: Self.b), store: try await twoAccountStore(),
                                   composing: composing, outbox: RecordingOutbox(), sendAs: RecordingSendAs())
        m.to = "someone@x.com"
        m.body = NSAttributedString(string: "typed")
        await m.saveDraftNow()
        let aOwn = try XCTUnwrap(m.identityGroups.first { $0.accountId == Self.a }?.identities.first)
        composing.saveDraftFailsForAccount = Self.a
        await m.selectIdentity(aOwn, accountId: Self.a)
        XCTAssertNotNil(m.moveNotice)

        composing.saveDraftFailsForAccount = nil
        await m.selectIdentity(aOwn, accountId: Self.a)

        XCTAssertEqual(m.sendingAccountId, Self.a, "precondition: the retry moved")
        XCTAssertNil(m.moveNotice)
    }

    /// Review 2026-09-28 (C5): the notice names the address the message still sends from, so choosing
    /// another address in the SAME account makes it wrong. It clears on any From change that lands.
    func testAMoveNoticeClearsOnASameAccountAddressChange() async throws {
        let composing = RecordingComposing()
        let sendAs = RecordingSendAs()
        let alias = SendAsIdentity(email: "alias-of-b@x.com")
        sendAs.aliasesByAccount = [Self.b: [alias]]
        let m = await ComposeModel(intent: .new(to: "", accountId: Self.b), store: try await twoAccountStore(),
                                   composing: composing, outbox: RecordingOutbox(), sendAs: sendAs)
        m.to = "someone@x.com"
        m.body = NSAttributedString(string: "typed")
        await m.saveDraftNow()
        let aOwn = try XCTUnwrap(m.identityGroups.first { $0.accountId == Self.a }?.identities.first)
        composing.saveDraftFailsForAccount = Self.a
        await m.selectIdentity(aOwn, accountId: Self.a)
        XCTAssertNotNil(m.moveNotice, "fixture premise")

        let bAlias = try XCTUnwrap(m.identityGroups.first { $0.accountId == Self.b }?.identities.first { $0.email == alias.email })
        await m.selectIdentity(bAlias, accountId: Self.b)

        XCTAssertNil(m.moveNotice, "the notice named an address that is no longer chosen")
    }

    /// M7: the coordinator's status line for it names the failure and where the message is.
    func testTheCoordinatorSaysAClosedComposeFailedAndWhereTheMessageIs() async throws {
        let c = MailboxCoordinator(store: try MailStore())
        c.composeFailedAfterClose(ComposeModel.draftFlushFailedMessage, savedInDrafts: true)
        XCTAssertEqual(c.statusMessage,
                       "Couldn't save your latest changes to this draft, so it was not sent. It is in Drafts.")
        XCTAssertEqual(MailboxCoordinator.composeFailedStatus("The network connection was lost.", savedInDrafts: false),
                       "Message not sent: The network connection was lost. It could not be saved to Drafts.")
    }

    /// M9: the plain part of a reply gets one blank line between regions, like its HTML: a typed part
    /// already ending in a blank line gets no second one.
    func testThePlainPartHasOneBlankLineBetweenRegions() {
        let out = ComposeAssembly.assemble(typed: OutgoingBody(html: "<div>hi</div><div><br></div>", text: "hi\n\n"),
                                           signatureHTML: "<div>Lee</div>",
                                           quoted: OutgoingBody(html: "<div>&gt; q</div>", text: "On x wrote:\n> q"))
        XCTAssertEqual(out.text, "hi\n\nLee\n\nOn x wrote:\n> q")
    }

    // MARK: GRE-512 final review, round 2 (N1, concern 4)

    private static let undoSignature = "<div>Lee Wang</div><div>Greenwich Steps</div>"
    /// An Undo-left draft as Gmail holds it: the assembled message, BOTH parts, signature verbatim in
    /// the HTML (so every skip condition can hold).
    private func undoLeftStore(signature: String = MultiAccountComposeTests.undoSignature) async throws -> MailStore {
        let out = ComposeAssembly.assemble(typed: OutgoingBody(html: "<div>hello</div>", text: "hello"),
                                           signatureHTML: signature, quoted: nil)
        return try await reopenableDraftStore(bPlain: out.text, bHTML: out.html)
    }

    /// N1: the signature was cut at reopen, then switched OFF, body untouched. Gmail's copy still
    /// holds the signature, so Send writes the draft without it (one write, no signature), then queues.
    func testSignatureOffAfterACutIsWrittenWithoutIt() async throws {
        let composing = RecordingComposing()
        composing.threadingHeadersByAccount = [Self.a: .none, Self.b: .none]
        let outbox = RecordingOutbox()
        let m = await reopenB(try await undoLeftStore(), composing, outbox: outbox, signature: Self.undoSignature)
        XCTAssertTrue(m.includeSignature, "fixture premise")
        m.includeSignature = false
        await m.send()
        XCTAssertEqual(m.sendState, .queued)
        XCTAssertEqual(composing.updates.count, 1, "Signature off was not written: the recipient gets the signature")
        let write = try XCTUnwrap(composing.updates.first)
        XCTAssertFalse(write.text?.contains("Lee Wang") == true, write.text ?? "nil")
        XCTAssertFalse(write.html?.contains("Lee Wang") == true, write.html ?? "nil")
        XCTAssertEqual(outbox.enqueues, [.init(kind: "existingDraft", accountId: Self.b, draftId: "draft-of-b")])
    }

    /// N1 through the failure message's own advice: headers unknown, a signature write needed (the
    /// address's signature markup changed, so the copy cannot go as it stands), Send fails and says
    /// "turn Signature off to send it now". Doing that sends WITHOUT the signature (an edit, written
    /// even with the headers still unreadable, as every edit is).
    func testTurningSignatureOffAsAdvisedSendsWithoutIt() async throws {
        let composing = RecordingComposing()
        composing.threadingHeaderFailures = Int.max
        let outbox = RecordingOutbox()
        // Same words, new markup: the plain text still ends with them (cut), the HTML does not hold it.
        let m = await reopenB(try await undoLeftStore(), composing, outbox: outbox,
                              signature: "<p>Lee Wang</p><p>Greenwich Steps</p>")
        XCTAssertTrue(m.includeSignature, "fixture premise: cut")
        await m.send()
        XCTAssertEqual(m.sendState, .failed(ComposeModel.threadingUnknownMessage))
        XCTAssertTrue(composing.updates.isEmpty)

        m.includeSignature = false
        await m.send()
        XCTAssertEqual(m.sendState, .queued)
        let write = try XCTUnwrap(composing.updates.last, "turning Signature off sent the signed copy as it stands")
        XCTAssertFalse(write.text?.contains("Lee Wang") == true, write.text ?? "nil")
        XCTAssertEqual(outbox.enqueues, [.init(kind: "existingDraft", accountId: Self.b, draftId: "draft-of-b")])
    }

    /// Concern 4: with every skip condition holding, no write (known headers too). Then each
    /// condition broken ALONE forces exactly one write at Send. (Condition 1, an editable reopened
    /// draft, cannot be broken to force a write: a read-only draft is by design never written, see
    /// `testAReadOnlyDraftIsStillSentAsItStands`.)
    func testEachSkipConditionBrokenAloneForcesAWrite() async throws {
        enum Break: CaseIterable { case none, noCut, gmailCopyChanged, signatureOff, edited, newMarkup }
        for broken in Break.allCases {
            let composing = RecordingComposing()
            composing.threadingHeadersByAccount = [Self.a: .none, Self.b: .none]
            let store: MailStore = broken == .noCut
                ? try await reopenableDraftStore(bPlain: "hello", bHTML: "<div>hello</div>")
                : try await undoLeftStore()
            let signature = broken == .newMarkup ? "<p>Lee Wang</p><p>Greenwich Steps</p>" : Self.undoSignature
            let m = await reopenB(store, composing, signature: signature)
            XCTAssertTrue(m.includeSignature, "\(broken): premise, the signature is on")
            switch broken {
            case .none, .noCut, .newMarkup: break
            case .gmailCopyChanged:
                // A write attempt that FAILS still counts: it may have landed.
                composing.updateDraftFails = true
                m.body = NSAttributedString(string: "edit")
                await m.saveDraftNow()
                composing.updateDraftFails = false
                m.body = NSAttributedString(string: "hello")
            case .signatureOff: m.includeSignature = false
            case .edited: m.body = NSAttributedString(string: "hello, edited")
            }
            let before = composing.updates.count
            await m.send()
            XCTAssertEqual(m.sendState, .queued, "\(broken)")
            XCTAssertEqual(composing.updates.count - before, broken == .none ? 0 : 1, "\(broken)")
        }
    }

    /// Concern 4, condition 3: edit, autosave, edit back, autosave. `lastSaved` equals the prefilled
    /// snapshot again, but Gmail holds the UNSIGNED editor form, so Send must write (signed).
    func testEditAutosaveRevertAutosaveForcesAWrite() async throws {
        let composing = RecordingComposing()
        composing.threadingHeadersByAccount = [Self.a: .none, Self.b: .none]
        let m = await reopenB(try await undoLeftStore(), composing, signature: Self.undoSignature)
        m.body = NSAttributedString(string: "hello, edited")
        await m.saveDraftNow()
        m.body = NSAttributedString(string: "hello")
        await m.saveDraftNow()
        XCTAssertFalse(m.isDirty, "premise: the screen is back to the prefilled draft")
        let before = composing.updates.count
        await m.send()
        XCTAssertEqual(composing.updates.count - before, 1, "sent Gmail's unsigned editor form as it stands")
        XCTAssertEqual(occurrences(of: Self.undoSignature, in: composing.updates.last?.html), 1)
    }

    /// Concern 4, condition 3's other half: a successful Discard write-back of the draft as read puts
    /// Gmail's copy back, so an unchanged Send after it goes as it stands again (no write).
    func testDiscardRestoresTheSkip() async throws {
        let composing = RecordingComposing()
        composing.threadingHeadersByAccount = [Self.a: .none, Self.b: .none]
        let m = await reopenB(try await undoLeftStore(), composing, signature: Self.undoSignature)
        m.body = NSAttributedString(string: "hello, edited")
        m.includeSignature = false
        await m.saveDraftNow()
        await m.discardChanges()
        XCTAssertTrue(m.includeSignature, "Discard did not switch the cut signature back on")
        let before = composing.updates.count
        await m.send()
        XCTAssertEqual(m.sendState, .queued)
        XCTAssertEqual(composing.updates.count, before, "a restored Undo-left draft was rewritten")
    }

    // MARK: GRE-512 final review, round 3

    /// Round 3, item 1: a NEW message whose send failed before its first autosave (no draft yet),
    /// then the window closes. The close saves it as a draft, and the report comes after that save,
    /// so it says the message IS in Drafts.
    func testAFailureReportedAtCloseSaysDraftsAfterTheCloseSaved() async throws {
        let composing = RecordingComposing()
        let outbox = RecordingOutbox()
        outbox.enqueueFailures = 1
        let m = await ComposeModel(intent: .new(to: "", accountId: Self.b), store: try await twoAccountStore(),
                                   composing: composing, outbox: outbox, sendAs: RecordingSendAs())
        var reported: [(String, Bool)] = []
        m.onFailedAfterClose = { reported.append(($0, $1)) }
        m.to = "x@y.com"
        m.body = NSAttributedString(string: "sent before any autosave")
        await m.send()
        guard case .failed = m.sendState else { return XCTFail("fixture premise: the send failed") }
        XCTAssertNil(m.draftId, "fixture premise: no draft yet")

        await m.finalizeOnClose()
        XCTAssertEqual(m.draftId, "new-draft", "the close did not save it")
        XCTAssertEqual(reported.count, 1)
        XCTAssertEqual(reported.first?.1, true, "reported as not in Drafts, though the close just saved it")
    }

    /// Round 3, item 2: a reopened draft with NO cut, signed by the setting. Send writes the SIGNED
    /// copy, then the enqueue fails. The user switches Signature off and sends again: Gmail's copy
    /// holds the signature, so there is one new write, and it carries none.
    func testSignatureOffAfterAFailedEnqueueRewritesWithoutIt() async throws {
        let composing = RecordingComposing()
        composing.threadingHeadersByAccount = [Self.a: .none, Self.b: .none]
        let outbox = RecordingOutbox()
        let m = await reopenB(try await reopenableDraftStore(bPlain: "hello", bHTML: "<div>hello</div>"), composing,
                              outbox: outbox, signature: Self.undoSignature)
        XCTAssertTrue(m.includeSignature, "fixture premise: signed by the setting")
        outbox.enqueueFailures = 1
        await m.send()
        guard case .failed = m.sendState else { return XCTFail("fixture premise: the enqueue failed") }
        XCTAssertEqual(occurrences(of: Self.undoSignature, in: composing.updates.last?.html), 1,
                       "fixture premise: Gmail's copy is now signed")

        m.includeSignature = false
        let before = composing.updates.count
        await m.send()
        XCTAssertEqual(m.sendState, .queued)
        XCTAssertEqual(composing.updates.count - before, 1, "sent Gmail's signed copy with Signature off")
        XCTAssertFalse(composing.updates.last?.html?.contains("Lee Wang") == true, composing.updates.last?.html ?? "nil")
    }
}
