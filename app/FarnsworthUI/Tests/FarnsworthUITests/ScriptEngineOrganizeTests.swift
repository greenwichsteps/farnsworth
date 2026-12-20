import XCTest
import FarnsworthScripting
@testable import FarnsworthUI
import MailStore

/// GRE-655 Task 4: the engine's organize, open and compose commands, run through a REAL
/// `MailboxCoordinator`, as the live app runs them. Two accounts, `a@x.com` (the migrated "primary" row)
/// and `b@y.com` (id "acctB"), each holding a message with the Gmail id "SAME" in its Inbox, plus a's
/// own `mA1` (Inbox, unread) and `mA2` (Inbox, read). Each account has its own user label "Work".
@MainActor
final class ScriptEngineOrganizeTests: XCTestCase {
    let a = Account.migratedID, b = "acctB"

    actor FakeFlush: MutationFlushing {
        func flush() async -> FlushOutcome { FlushOutcome() }
    }

    /// Records each `saveDraft`; every other call fails as `NoComposing` does.
    final class Drafts: MailComposing, @unchecked Sendable {
        struct Call: Equatable {
            let to: [String], cc: [String], bcc: [String], subject: String, text: String?, html: String?
            let accountId: String
        }
        private let lock = NSLock()
        private var _calls: [Call] = []
        var calls: [Call] { lock.withLock { _calls } }
        let none = NoComposing()

        func saveDraft(to: [String], cc: [String], bcc: [String], subject: String, text: String?, html: String?,
                       attachments: [ComposeAttachment], threadId: String?, from: String?, inReplyTo: String?,
                       references: [String], accountId: String) async throws -> DraftWrite {
            lock.withLock {
                _calls.append(Call(to: to, cc: cc, bcc: bcc, subject: subject, text: text, html: html,
                                   accountId: accountId))
            }
            return DraftWrite(draftId: "r-draft-1", messageId: "mDraft")
        }
        func updateDraft(id: String, to: [String], cc: [String], bcc: [String], subject: String, text: String?,
                         html: String?, attachments: [ComposeAttachment], threadId: String?, from: String?,
                         inReplyTo: String?, references: [String], accountId: String) async throws -> DraftWrite {
            try await none.updateDraft(id: id, to: to, cc: cc, bcc: bcc, subject: subject, text: text, html: html,
                                       attachments: attachments, threadId: threadId, from: from,
                                       inReplyTo: inReplyTo, references: references, accountId: accountId)
        }
        func deleteDraft(id: String, accountId: String) async throws {
            try await none.deleteDraft(id: id, accountId: accountId)
        }
        func draftMessageID(id: String, accountId: String) async throws -> String? {
            try await none.draftMessageID(id: id, accountId: accountId)
        }
        func adoptDraftVersion(draftId: String, messageID: String, accountId: String) async throws {
            try await none.adoptDraftVersion(draftId: draftId, messageID: messageID, accountId: accountId)
        }
        func dropReplacedDraftCopy(messageID: String, draftId: String, accountId: String) async throws {
            try await none.dropReplacedDraftCopy(messageID: messageID, draftId: draftId, accountId: accountId)
        }
        func resolveDraftID(messageID: String, accountId: String) async throws -> String? {
            try await none.resolveDraftID(messageID: messageID, accountId: accountId)
        }
        func threadingHeaders(messageID: String, accountId: String) async throws -> ThreadingHeaders {
            try await none.threadingHeaders(messageID: messageID, accountId: accountId)
        }
        func replyContext(parentID: String, all: Bool, selfAddresses: Set<String>,
                          accountId: String) async throws -> ReplyContext {
            try await none.replyContext(parentID: parentID, all: all, selfAddresses: selfAddresses, accountId: accountId)
        }
    }

    // MARK: Fixture

    func fixture() async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertAccount(Account(id: a, email: "a@x.com", displayName: "Ann", sortIndex: 0))
        try await s.upsertAccount(Account(id: b, email: "b@y.com", displayName: "Bob", sortIndex: 1))
        var labels: [Label] = []
        for acct in [a, b] {
            for id in ["INBOX", "UNREAD", "STARRED", "IMPORTANT", "SENT", "DRAFT", "TRASH", "SPAM"] {
                labels.append(Label(id: id, name: id, type: "system", accountId: acct))
            }
        }
        labels.append(Label(id: "Label_A", name: "Work", type: "user", accountId: a))
        labels.append(Label(id: "Label_B", name: "Work", type: "user", accountId: b))
        labels.append(Label(id: "Label_P", name: "Personal", type: "user", accountId: a))
        try await s.upsertLabels(labels)
        try await s.upsertThreads([Thread(id: "tA", accountId: a), Thread(id: "SAME", accountId: a),
                                   Thread(id: "SAME", accountId: b)])
        try await s.upsertMessages([
            Message(id: "mA1", threadId: "tA", sender: "x@q.com", subject: "One",
                    internalDate: Date(timeIntervalSince1970: 100), accountId: a),
            Message(id: "mA2", threadId: "tA", sender: "y@q.com", subject: "Two",
                    internalDate: Date(timeIntervalSince1970: 200), accountId: a),
            Message(id: "SAME", threadId: "SAME", subject: "A copy", internalDate: Date(timeIntervalSince1970: 50), accountId: a),
            Message(id: "SAME", threadId: "SAME", subject: "B copy", internalDate: Date(timeIntervalSince1970: 60), accountId: b),
        ])
        try await s.upsertMessageLabels(
            ["INBOX", "UNREAD"].map { MessageLabel(messageId: "mA1", labelId: $0, accountId: a) } +
            ["INBOX"].map { MessageLabel(messageId: "mA2", labelId: $0, accountId: a) } +
            ["INBOX", "UNREAD"].map { MessageLabel(messageId: "SAME", labelId: $0, accountId: a) } +
            ["INBOX", "UNREAD"].map { MessageLabel(messageId: "SAME", labelId: $0, accountId: b) })
        return s
    }

    func coordinator(_ s: MailStore) async -> MailboxCoordinator {
        let c = MailboxCoordinator(store: s, flush: FakeFlush(), scopeDefaults: .transient(),
                                   notificationDefaults: .transient(), focusPauseDefaults: .transient())
        await c.start()
        return c
    }

    func engine(_ s: MailStore, _ c: MailboxCoordinator?, on: Set<ScriptLevel> = [.readOrganize],
                compose: any MailComposing = NoComposing()) -> ScriptEngine {
        ScriptEngine(
            consent: ScriptingConsent(store: ScriptEngineReadTests.Switches(on), auth: ScriptEngineReadTests.NoAuth()),
            seams: .init(store: s, compose: compose, bodies: NoBodyFetch(),
                         attachments: ScriptEngineReadTests.Files(), search: NoSearch()),
            mailbox: { c })
    }

    func labels(_ s: MailStore, _ id: String, _ account: String) async throws -> Set<String> {
        try await s.labelIDs(forMessage: id, accountId: account)
    }

    func ok(_ r: Result<ScriptResult, ScriptError>, file: StaticString = #filePath, line: UInt = #line) {
        switch r {
        case .success(let v): XCTAssertEqual(v, .ok(nil), file: file, line: line)
        case .failure(let e): XCTFail("unexpected error \(e)", file: file, line: line)
        }
    }

    func code(_ r: Result<ScriptResult, ScriptError>) -> ScriptErrorCode? {
        if case .failure(let e) = r { return e.code }
        return nil
    }

    // MARK: Organize

    func testArchiveRemovesInboxThroughCoordinator() async throws {
        let s = try await fixture()
        let c = await coordinator(s)
        XCTAssertNil(c.pendingUndo)

        ok(await engine(s, c).run(.archive(MessageID(account: nil, id: "mA1"))))

        let now = try await labels(s, "mA1", a)
        XCTAssertFalse(now.contains("INBOX"))
        // Only the coordinator offers Undo; a direct store write would leave this nil.
        XCTAssertNotNil(c.pendingUndo, "archive did not go through the coordinator")
        let sibling = try await labels(s, "mA2", a)
        XCTAssertEqual(sibling, ["INBOX"], "a message command must not touch the rest of its thread")
    }

    func testArchiveOtherAccountUntouched() async throws {
        let s = try await fixture()
        let c = await coordinator(s)

        ok(await engine(s, c).run(.archive(MessageID(account: "a@x.com", id: "SAME"))))

        let mine = try await labels(s, "SAME", a)
        let theirs = try await labels(s, "SAME", b)
        XCTAssertEqual(mine, ["UNREAD"])
        XCTAssertEqual(theirs, ["INBOX", "UNREAD"], "the other account's message with the same id changed")
    }

    func testArchiveAmbiguousIdChangesNothing() async throws {
        let s = try await fixture()
        let c = await coordinator(s)

        let r = await engine(s, c).run(.archive(MessageID(account: nil, id: "SAME")))

        XCTAssertEqual(code(r), .ambiguous)
        let mine = try await labels(s, "SAME", a)
        let theirs = try await labels(s, "SAME", b)
        XCTAssertEqual(mine, ["INBOX", "UNREAD"])
        XCTAssertEqual(theirs, ["INBOX", "UNREAD"])
    }

    func testLabelUnknownNameIsNotFound() async throws {
        let s = try await fixture()
        let c = await coordinator(s)

        let r = await engine(s, c).run(.label(MessageID(account: nil, id: "mA1"), label: "Nope"))

        XCTAssertEqual(code(r), .notFound)
        let now = try await labels(s, "mA1", a)
        XCTAssertEqual(now, ["INBOX", "UNREAD"])
        XCTAssertNil(c.pendingUndo)
    }

    func testLabelUsesTheMessagesOwnAccountsLabel() async throws {
        let s = try await fixture()
        let c = await coordinator(s)

        ok(await engine(s, c).run(.label(MessageID(account: "b@y.com", id: "SAME"), label: "work")))

        let theirs = try await labels(s, "SAME", b)
        let mine = try await labels(s, "SAME", a)
        XCTAssertEqual(theirs, ["INBOX", "UNREAD", "Label_B"])
        XCTAssertEqual(mine, ["INBOX", "UNREAD"])
    }

    func testLabelNameOfAnotherAccountOnlyIsNotFound() async throws {
        let s = try await fixture()
        let c = await coordinator(s)

        // "Personal" exists only in a@x.com; b's message cannot carry it.
        let r = await engine(s, c).run(.label(MessageID(account: "b@y.com", id: "SAME"), label: "Personal"))

        XCTAssertEqual(code(r), .notFound)
        let theirs = try await labels(s, "SAME", b)
        XCTAssertEqual(theirs, ["INBOX", "UNREAD"])
    }

    func testUnlabelRemovesLabel() async throws {
        let s = try await fixture()
        let c = await coordinator(s)
        let e = engine(s, c)
        ok(await e.run(.label(MessageID(account: nil, id: "mA2"), label: "Work")))

        ok(await e.run(.unlabel(MessageID(account: nil, id: "mA2"), label: "Work")))

        let now = try await labels(s, "mA2", a)
        XCTAssertEqual(now, ["INBOX"])
    }

    func testMarkUnreadAddsUnread() async throws {
        let s = try await fixture()
        let c = await coordinator(s)

        ok(await engine(s, c).run(.markUnread(MessageID(account: nil, id: "mA2"))))

        let now = try await labels(s, "mA2", a)
        XCTAssertEqual(now, ["INBOX", "UNREAD"])
    }

    func testMarkReadRemovesUnread() async throws {
        let s = try await fixture()
        let c = await coordinator(s)

        ok(await engine(s, c).run(.markRead(MessageID(account: nil, id: "mA1"))))

        let now = try await labels(s, "mA1", a)
        XCTAssertEqual(now, ["INBOX"])
    }

    func testStarThenUnstar() async throws {
        let s = try await fixture()
        let c = await coordinator(s)
        let e = engine(s, c)

        ok(await e.run(.star(MessageID(account: nil, id: "mA1"))))
        let starred = try await labels(s, "mA1", a)
        XCTAssertTrue(starred.contains("STARRED"))

        ok(await e.run(.unstar(MessageID(account: nil, id: "mA1"))))
        let unstarred = try await labels(s, "mA1", a)
        XCTAssertFalse(unstarred.contains("STARRED"))
    }

    func testMoveToInboxAfterArchive() async throws {
        let s = try await fixture()
        let c = await coordinator(s)
        let e = engine(s, c)
        ok(await e.run(.archive(MessageID(account: nil, id: "mA2"))))

        ok(await e.run(.moveToInbox(MessageID(account: nil, id: "mA2"))))

        let now = try await labels(s, "mA2", a)
        XCTAssertEqual(now, ["INBOX"])
    }

    func testRefusedLabelFailsHonestly() async throws {
        let s = try await fixture()
        // The coordinator's store has no row for a's "Work" label (a stale label, deleted elsewhere), so
        // `applyLabel` cannot write it and returns false.
        let other = try await fixture()
        try await other.deleteLabel(id: "Label_A", accountId: a)
        let c = await coordinator(other)

        let r = await engine(s, c).run(.label(MessageID(account: nil, id: "mA1"), label: "Work"))

        guard case .failure(let error) = r else { return XCTFail("a refused label reported success") }
        XCTAssertEqual(error, ScriptError(code: .failed, message: "Farnsworth could not make the change."))
        let now = try await labels(s, "mA1", a)
        let theirs = try await labels(other, "mA1", a)
        XCTAssertEqual(now, ["INBOX", "UNREAD"])
        XCTAssertEqual(theirs, ["INBOX", "UNREAD"])
    }

    func testChangeMissingOnReReadFailsHonestly() async throws {
        let s = try await fixture()
        // The coordinator archives in a store the engine does not read, so the re-read finds the message
        // still in the Inbox: the check after the action, not the action's own report, decides.
        let c = await coordinator(try await fixture())

        let r = await engine(s, c).run(.archive(MessageID(account: nil, id: "mA1")))

        guard case .failure(let error) = r else { return XCTFail("an unmade change reported success") }
        XCTAssertEqual(error, ScriptError(code: .failed, message: "Farnsworth could not make the change."))
        let now = try await labels(s, "mA1", a)
        XCTAssertEqual(now, ["INBOX", "UNREAD"])
    }

    func testOrganizeNeedsSwitch() async throws {
        let s = try await fixture()
        let c = await coordinator(s)
        let e = engine(s, c, on: [])

        for request in [ScriptRequest.archive(MessageID(account: nil, id: "mA1")),
                        .label(MessageID(account: nil, id: "mA1"), label: "Work"),
                        .markRead(MessageID(account: nil, id: "mA1")),
                        .star(MessageID(account: nil, id: "mA1")),
                        .saveDraft(Compose(to: ["x@q.com"], account: "a@x.com"))] {
            let r = await e.run(request)
            XCTAssertEqual(code(r), .permission, request.name)
        }
        let now = try await labels(s, "mA1", a)
        XCTAssertEqual(now, ["INBOX", "UNREAD"])
        XCTAssertNil(c.pendingUndo)
    }

    func testOrganizeWithoutMailboxIsNotReady() async throws {
        let s = try await fixture()

        let r = await engine(s, nil).run(.archive(MessageID(account: nil, id: "mA1")))

        XCTAssertEqual(code(r), .notReady)
        let now = try await labels(s, "mA1", a)
        XCTAssertEqual(now, ["INBOX", "UNREAD"])
    }

    // MARK: Open and compose (level 1)

    func testOpenNeedsNoSwitch() async throws {
        let s = try await fixture()
        let c = await coordinator(s)

        ok(await engine(s, c, on: []).run(.open(.search("from:x"))))

        XCTAssertEqual(c.searchQuery, "from:x")
    }

    func testOpenInboxOfNamedAccountScopesToIt() async throws {
        let s = try await fixture()
        let c = await coordinator(s)

        ok(await engine(s, c, on: []).run(.open(.inbox(account: "b@y.com"))))

        XCTAssertEqual(c.scopedAccounts, [b])
        XCTAssertEqual(c.selection, .systemLabel(id: "INBOX", name: "Inbox"))
    }

    func testOpenLabelInNamedAccountSelectsThatAccountsLabel() async throws {
        let s = try await fixture()
        let c = await coordinator(s)

        ok(await engine(s, c, on: []).run(.open(.label(name: "Work", account: "b@y.com"))))

        guard case .userLabel(let label) = c.selection else { return XCTFail("selection \(String(describing: c.selection))") }
        XCTAssertEqual(label.account, b)
        XCTAssertEqual(label.labelID, "Label_B")
    }

    func testOpenLabelInTwoAccountsIsAmbiguous() async throws {
        let s = try await fixture()
        let c = await coordinator(s)

        let r = await engine(s, c, on: []).run(.open(.label(name: "Work", account: nil)))

        XCTAssertEqual(code(r), .ambiguous)
    }

    func testLevelOneErrorNamesNoAccountWithReadSwitchOff() async throws {
        let s = try await fixture()
        let c = await coordinator(s)

        let r = await engine(s, c, on: []).run(.open(.label(name: "Work", account: nil)))

        guard case .failure(let error) = r else { return XCTFail("expected ambiguous") }
        XCTAssertEqual(error.code, .ambiguous)
        XCTAssertFalse(error.message.contains("a@x.com"), error.message)
        XCTAssertFalse(error.message.contains("b@y.com"), error.message)
        XCTAssertFalse(error.message.contains("Work"), error.message)
    }

    func testLevelOneErrorIsDetailedWithReadSwitchOn() async throws {
        let s = try await fixture()
        let c = await coordinator(s)

        let r = await engine(s, c, on: [.readOrganize]).run(.open(.label(name: "Work", account: nil)))

        guard case .failure(let error) = r else { return XCTFail("expected ambiguous") }
        XCTAssertEqual(error.code, .ambiguous)
        XCTAssertTrue(error.message.contains("a@x.com"), error.message)
        XCTAssertTrue(error.message.contains("b@y.com"), error.message)
    }

    func testLevelOneNotFoundNamesNothingWithReadSwitchOff() async throws {
        let s = try await fixture()
        let c = await coordinator(s)
        let e = engine(s, c, on: [])

        for request in [ScriptRequest.open(.message(MessageID(account: nil, id: "secret-id"))),
                        .reply(MessageID(account: nil, id: "secret-id"), all: false, body: nil, send: false),
                        .draft(Compose(to: ["x@q.com"], account: "probe@z.com")),
                        .check(account: "probe@z.com")] {
            let r = await e.run(request)
            guard case .failure(let error) = r else { XCTFail("\(request.name) succeeded"); continue }
            XCTAssertEqual(error.code, .notFound, request.name)
            XCTAssertEqual(error.message, "Farnsworth could not find that.", request.name)
        }
    }

    func testDraftSetsComposeIntent() async throws {
        let s = try await fixture()
        let c = await coordinator(s)
        let compose = Compose(to: ["x@q.com", "y@q.com"], cc: ["c@q.com"], bcc: ["d@q.com"], subject: "Hi",
                              body: "Hello", account: "b@y.com")

        ok(await engine(s, c, on: []).run(.draft(compose)))

        XCTAssertEqual(c.composeIntent, .new(to: "x@q.com, y@q.com", accountId: b,
                                             seed: ComposeSeed(cc: "c@q.com", bcc: "d@q.com", subject: "Hi",
                                                               body: "Hello")))
    }

    func testDraftWithoutAccountUsesNewMessageDefault() async throws {
        let s = try await fixture()
        let c = await coordinator(s)
        let expected = try XCTUnwrap(c.newMessageDefaultAccount)

        ok(await engine(s, c, on: []).run(.draft(Compose(to: ["x@q.com"]))))

        XCTAssertEqual(c.composeIntent, .new(to: "x@q.com", accountId: expected, seed: ComposeSeed()))
    }

    func testReplyWithoutSendOpensReplyInItsAccount() async throws {
        let s = try await fixture()
        let c = await coordinator(s)
        let e = engine(s, c, on: [])

        ok(await e.run(.reply(MessageID(account: "b@y.com", id: "SAME"), all: false, body: "ignored", send: false)))
        XCTAssertEqual(c.composeIntent, .reply(parentID: "SAME", accountId: b))

        ok(await e.run(.reply(MessageID(account: nil, id: "mA1"), all: true, body: nil, send: false)))
        XCTAssertEqual(c.composeIntent, .replyAll(parentID: "mA1", accountId: a))
    }

    func testCheckNeedsNoSwitch() async throws {
        let s = try await fixture()
        let c = await coordinator(s)

        ok(await engine(s, c, on: []).run(.check(account: nil)))
        let r = await engine(s, c, on: []).run(.check(account: "nobody@z.com"))
        XCTAssertEqual(code(r), .notFound)
    }

    // MARK: Save draft (level 2)

    func testSaveDraftWritesPlainTextDraft() async throws {
        let s = try await fixture()
        let drafts = Drafts()
        let compose = Compose(to: ["x@q.com"], cc: ["c@q.com"], subject: "Hi", body: "Hello", account: "b@y.com")

        let r = await engine(s, nil, compose: drafts).run(.saveDraft(compose))

        // The draft's MESSAGE id, the one `send-draft` and `read` take (Task 9 fix round 1).
        XCTAssertEqual(try r.get(), .queued(id: "mDraft", sendsAt: nil))
        XCTAssertEqual(drafts.calls, [.init(to: ["x@q.com"], cc: ["c@q.com"], bcc: [], subject: "Hi",
                                            text: "Hello", html: nil, accountId: b)])
    }

    func testSaveDraftWithTwoAccountsAndNoneNamedIsUsage() async throws {
        let s = try await fixture()
        let drafts = Drafts()

        let r = await engine(s, nil, compose: drafts).run(.saveDraft(Compose(to: ["x@q.com"])))

        XCTAssertEqual(code(r), .usage)
        XCTAssertEqual(drafts.calls, [])
    }
}
