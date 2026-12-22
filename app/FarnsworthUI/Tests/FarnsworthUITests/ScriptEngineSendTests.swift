import XCTest
import FarnsworthScripting
@testable import FarnsworthUI
import MailStore

/// GRE-655 Task 5: the level-3 commands (`send`, `reply --send`, `send-draft`), run through a REAL
/// `MailboxCoordinator`, as the live app runs them. A scripted send must go into the outbox held for the
/// Undo Send delay and put up the coordinator's Undo Send offer, exactly as a send from the window does.
///
/// Two accounts, `a@x.com` (the migrated "primary" row) and `b@y.com` (id "acctB"), each holding a
/// message with the Gmail id "SAME" (thread "SAME"), plus a's draft `dA` (thread "tD").
@MainActor
final class ScriptEngineSendTests: XCTestCase {
    let a = Account.migratedID, b = "acctB"

    actor FakeFlush: MutationFlushing {
        func flush() async -> FlushOutcome { FlushOutcome() }
    }

    /// Records every enqueue with every argument; optionally throws.
    final class Outbox: Outboxing, @unchecked Sendable {
        struct New: Equatable {
            let to, cc, bcc, subject: String
            let text: String?, html: String?
            let inReplyTo: String?, references: [String], threadId: String?
            let sendAfter: Date?, from: String?, accountId: String
        }
        struct Existing: Equatable {
            let draftId: String, threadId: String?, toSummary: String, subject: String
            let sendAfter: Date?, accountId: String
        }
        private let lock = NSLock()
        private var _new: [New] = [], _existing: [Existing] = [], _undone: [String] = []
        var new: [New] { lock.withLock { _new } }
        var existing: [Existing] { lock.withLock { _existing } }
        var undone: [String] { lock.withLock { _undone } }
        var count: Int { new.count + existing.count }
        var shouldThrow = false
        struct Boom: Error, LocalizedError { var errorDescription: String? { "boom z@q.com" } }

        func enqueue(to: String, cc: String, bcc: String, subject: String, text: String?, html: String?,
                     attachments: [ComposeAttachment], inReplyTo: String?, references: [String],
                     threadId: String?, sendAfter: Date?, from: String?, accountId: String) async throws -> String {
            if shouldThrow { throw Boom() }
            lock.withLock {
                _new.append(New(to: to, cc: cc, bcc: bcc, subject: subject, text: text, html: html,
                                inReplyTo: inReplyTo, references: references, threadId: threadId,
                                sendAfter: sendAfter, from: from, accountId: accountId))
            }
            return "entry-\(new.count)"   // entry-1, entry-2, ...: each held send is its own entry
        }
        func enqueueExistingDraft(draftId: String, threadId: String?, toSummary: String, subject: String,
                                  sendAfter: Date?, accountId: String) async throws -> String {
            if shouldThrow { throw Boom() }
            lock.withLock {
                _existing.append(Existing(draftId: draftId, threadId: threadId, toSummary: toSummary,
                                          subject: subject, sendAfter: sendAfter, accountId: accountId))
            }
            return "entry-2"
        }
        private var _flushes = 0
        /// `afterSend` syncs, and every sync flushes the outbox: how a test sees that it ran.
        var flushes: Int { lock.withLock { _flushes } }
        func flush() async -> [AccountSyncFailure] { lock.withLock { _flushes += 1 }; return [] }
        func flushIgnoringHolds() async -> [AccountSyncFailure] { [] }
        func retry(id: String) async {}
        func cancel(id: String) async {}
        func undo(id: String) async -> Bool { lock.withLock { _undone.append(id) }; return true }
        func entries(accounts: Set<String>) async -> [OutboxUIEntry] { [] }
    }

    /// A canned reply context and draft-id map, recording what each call was asked.
    final class Composing: MailComposing, @unchecked Sendable {
        struct ReplyCall: Equatable { let parentID: String, all: Bool, selfAddresses: Set<String>, accountId: String }
        private let lock = NSLock()
        private var _replyCalls: [ReplyCall] = []
        var replyCalls: [ReplyCall] { lock.withLock { _replyCalls } }
        var context = ReplyContext(to: "Jane <jane@q.com>", cc: "", subject: "Re: Hello", inReplyTo: "<p@q.com>",
                                   references: ["<r1@q.com>", "<p@q.com>"], threadId: "SAME")
        var drafts: [String: String] = [:]   // "account/message" -> draft id
        let none = NoComposing()

        /// When set, `saveDraft` behaves as the live composer does: Gmail answers with a draft id and a
        /// message id, and the message is placed in the store at once with its DRAFT label
        /// (`Composer.placeLocally`), before any sync.
        var saves: (write: DraftWrite, threadId: String, store: MailStore)?

        private var _saveCalls: [[String]] = []
        /// Each `saveDraft` call's To, Cc and Bcc, in that order, as the engine passed them.
        var saveCalls: [[String]] { lock.withLock { _saveCalls } }

        func saveDraft(to: [String], cc: [String], bcc: [String], subject: String, text: String?, html: String?,
                       attachments: [ComposeAttachment], threadId: String?, from: String?, inReplyTo: String?,
                       references: [String], accountId: String) async throws -> DraftWrite {
            lock.withLock { _saveCalls.append(to + cc + bcc) }
            if let saves, let messageID = saves.write.messageId {
                try await saves.store.upsertThreads([Thread(id: saves.threadId, accountId: accountId)])
                try await saves.store.upsertMessages(
                    [Message(id: messageID, threadId: saves.threadId, toRecipients: to.joined(separator: ", "),
                             subject: subject, internalDate: Date(), accountId: accountId)],
                    labels: [MessageLabel(messageId: messageID, labelId: "DRAFT", accountId: accountId)])
                lock.withLock { drafts["\(accountId)/\(messageID)"] = saves.write.draftId }
                return saves.write
            }
            return try await none.saveDraft(to: to, cc: cc, bcc: bcc, subject: subject, text: text, html: html,
                                     attachments: attachments, threadId: threadId, from: from, inReplyTo: inReplyTo,
                                     references: references, accountId: accountId)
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
            drafts["\(accountId)/\(messageID)"]
        }
        func threadingHeaders(messageID: String, accountId: String) async throws -> ThreadingHeaders {
            try await none.threadingHeaders(messageID: messageID, accountId: accountId)
        }
        func replyContext(parentID: String, all: Bool, selfAddresses: Set<String>,
                          accountId: String) async throws -> ReplyContext {
            lock.withLock {
                _replyCalls.append(ReplyCall(parentID: parentID, all: all, selfAddresses: selfAddresses,
                                             accountId: accountId))
            }
            return context
        }
    }

    // MARK: Fixture

    func fixture(twoAccounts: Bool = true) async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertAccount(Account(id: a, email: "a@x.com", displayName: "Ann", sortIndex: 0))
        var labels: [Label] = []
        let accounts = twoAccounts ? [a, b] : [a]
        if twoAccounts {
            try await s.upsertAccount(Account(id: b, email: "b@y.com", displayName: "Bob", sortIndex: 1))
        }
        for acct in accounts {
            for id in ["INBOX", "UNREAD", "SENT", "DRAFT"] {
                labels.append(Label(id: id, name: id, type: "system", accountId: acct))
            }
        }
        try await s.upsertLabels(labels)
        try await s.upsertThreads(accounts.map { Thread(id: "SAME", accountId: $0) } + [Thread(id: "tD", accountId: a)])
        try await s.upsertMessages(accounts.map {
            Message(id: "SAME", threadId: "SAME", sender: "Jane <jane@q.com>", subject: "Hello",
                    internalDate: Date(timeIntervalSince1970: 50), accountId: $0)
        } + [Message(id: "dA", threadId: "tD", toRecipients: "z@q.com", subject: "Draft subject",
                     internalDate: Date(timeIntervalSince1970: 60), accountId: a)])
        try await s.upsertMessageLabels(
            accounts.map { MessageLabel(messageId: "SAME", labelId: "INBOX", accountId: $0) }
                + [MessageLabel(messageId: "dA", labelId: "DRAFT", accountId: a)])
        return s
    }

    func coordinator(_ s: MailStore, _ outbox: Outbox, delay: Double) async -> MailboxCoordinator {
        let c = MailboxCoordinator(store: s, flush: FakeFlush(), outbox: outbox, scopeDefaults: .transient(),
                                   notificationDefaults: .transient(), focusPauseDefaults: .transient())
        c.undoSendSeconds = delay
        await c.start()
        return c
    }

    /// The engine has no outbox of its own: it enqueues through the coordinator's, the `Outbox` fake
    /// `coordinator(_:_:delay:)` injects, so enqueue, Undo and the flush share one object.
    func engine(_ s: MailStore, _ c: MailboxCoordinator?,
                on: Set<ScriptLevel> = [.send], compose: any MailComposing = Composing(),
                sendAs: any SendAsListing = NoSendAs()) -> ScriptEngine {
        ScriptEngine(
            consent: ScriptingConsent(store: ScriptEngineReadTests.Switches(on), auth: ScriptEngineReadTests.NoAuth()),
            seams: .init(store: s, compose: compose, bodies: NoBodyFetch(),
                         attachments: ScriptEngineReadTests.Files(), search: NoSearch(), sendAs: sendAs),
            mailbox: { c })
    }

    /// Each account's From addresses, as Gmail lists them; or a failed read.
    struct Aliases: SendAsListing {
        var byAccount: [String: [String]] = [:]
        var fails = false
        struct Offline: Error {}
        func addresses(accountId: String) async throws -> [SendAsIdentity] {
            if fails { throw Offline() }
            return (byAccount[accountId] ?? []).map {
                SendAsIdentity(email: $0, displayName: nil, signatureHTML: nil, isPrimary: false)
            }
        }
    }

    func code(_ r: Result<ScriptResult, ScriptError>) -> ScriptErrorCode? {
        if case .failure(let e) = r { return e.code }
        return nil
    }

    func queued(_ r: Result<ScriptResult, ScriptError>, file: StaticString = #filePath,
                line: UInt = #line) -> (id: String, sendsAt: String?)? {
        switch r {
        case .success(.queued(let id, let sendsAt)): return (id, sendsAt)
        case .success(let other): XCTFail("not queued: \(other)", file: file, line: line)
        case .failure(let e): XCTFail("unexpected error \(e)", file: file, line: line)
        }
        return nil
    }

    /// `XCTAssertEqual(try await ...)` does not compile, so the run happens here, outside the autoclosure.
    func expect(_ e: ScriptEngine, _ request: ScriptRequest, _ expected: ScriptErrorCode, _ note: String = "",
                file: StaticString = #filePath, line: UInt = #line) async {
        let r = await e.run(request)
        XCTAssertEqual(code(r), expected, note, file: file, line: line)
    }

    func sent(_ e: ScriptEngine, _ request: ScriptRequest, file: StaticString = #filePath,
              line: UInt = #line) async throws -> (id: String, sendsAt: String?) {
        let r = await e.run(request)
        return try XCTUnwrap(queued(r, file: file, line: line), file: file, line: line)
    }

    let hello = Compose(to: ["z@q.com"], subject: "Hi", body: "Body text", account: "a@x.com")

    // MARK: Permission

    func testSendNeedsSendSwitch() async throws {
        let s = try await fixture()
        let ob = Outbox()
        let c = await coordinator(s, ob, delay: 10)
        let e = engine(s, c, on: [.readOrganize])

        await expect(e, .send(hello), .permission)
        await expect(e, .reply(MessageID(account: "a@x.com", id: "SAME"), all: false,
                                               body: "x", send: true), .permission)
        await expect(e, .sendDraft(MessageID(account: nil, id: "dA")), .permission)
        XCTAssertEqual(ob.count, 0)
        XCTAssertNil(c.statusAction)
    }

    // MARK: send

    func testSendHonorsUndoDelay() async throws {
        let s = try await fixture()
        let ob = Outbox()
        let c = await coordinator(s, ob, delay: 10)

        let r = await engine(s, c).run(.send(hello))

        let q = try XCTUnwrap(queued(r))
        XCTAssertEqual(q.id, "entry-1")
        XCTAssertNotNil(q.sendsAt)
        let sent = try XCTUnwrap(ob.new.first)
        XCTAssertEqual(ob.new.count, 1)
        let hold = try XCTUnwrap(sent.sendAfter, "queued with no hold")
        XCTAssertEqual(hold.timeIntervalSinceNow, 10, accuracy: 1)
        XCTAssertEqual(q.sendsAt, hold.formatted(.iso8601))
        XCTAssertEqual(sent.to, "z@q.com")
        XCTAssertEqual(sent.subject, "Hi")
        XCTAssertEqual(sent.text, "Body text")
        XCTAssertNil(sent.html)
        XCTAssertNil(sent.threadId)
        XCTAssertNil(sent.inReplyTo)
        // The coordinator's own Undo Send offer, for THIS entry.
        let offer = try XCTUnwrap(c.statusAction, "no Undo Send offer")
        XCTAssertEqual(offer.title, "Undo Send")
        offer.run()
        for _ in 0..<1000 where ob.undone.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(ob.undone, ["entry-1"])
        c.undoSendTask?.cancel()
    }

    /// Two scripted sends inside one hold each keep their own Undo (founder, 2026-12-03), named by the
    /// recipient and subject the script gave, newest first.
    func testTwoScriptedSendsInOneHoldEachOfferUndo() async throws {
        let s = try await fixture()
        let ob = Outbox()
        let c = await coordinator(s, ob, delay: 10)
        defer { c.heldSends.forEach { $0.task.cancel() } }

        _ = try await sent(engine(s, c), .send(hello))
        _ = try await sent(engine(s, c), .send(Compose(to: ["y@q.com"], subject: "Again", body: "b", account: "a@x.com")))

        let offer = try XCTUnwrap(c.statusAction, "no Undo Send offer")
        XCTAssertEqual(offer.message, "2 messages sent.")
        XCTAssertEqual(offer.choices.map(\.title), ["To y@q.com: Again", "To z@q.com: Hi"])
        offer.choices[1].run()
        for _ in 0..<200 where ob.undone.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(ob.undone, ["entry-1"], "the first send's choice did not take back the first send")
        XCTAssertEqual(c.heldSends.map(\.entryID), ["entry-2"], "the second send lost its Undo")
    }

    /// Final review: the window pushes Settings > Undo Send into the coordinator only from RootView's
    /// `.task`, which may not have run when a script sends right after the window opens. The coordinator
    /// reads the stored setting itself when it is made, so the first scripted send is held for it.
    func testColdStartSendUsesTheStoredUndoDelay() async throws {
        let s = try await fixture()
        let ob = Outbox()
        let suite = "ScriptEngineSendTests.cold.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(30.0, forKey: UndoSendDelay.storageKey)
        let c = MailboxCoordinator(store: s, flush: FakeFlush(), outbox: ob, scopeDefaults: .transient(),
                                   notificationDefaults: .transient(), focusPauseDefaults: .transient(),
                                   undoSendDefaults: defaults)
        await c.start()   // no `undoSendSeconds =`: RootView has not run

        let q = try await sent(engine(s, c), .send(hello))

        let hold = try XCTUnwrap(ob.new.first?.sendAfter, "queued with no hold")
        XCTAssertEqual(hold.timeIntervalSinceNow, 30, accuracy: 1)
        XCTAssertEqual(q.sendsAt, hold.formatted(.iso8601))
        c.undoSendTask?.cancel()

        // Off is stored as 0 and read as 0, not as the default.
        defaults.set(0.0, forKey: UndoSendDelay.storageKey)
        let off = MailboxCoordinator(store: s, flush: FakeFlush(), outbox: Outbox(), scopeDefaults: .transient(),
                                     notificationDefaults: .transient(), focusPauseDefaults: .transient(),
                                     undoSendDefaults: defaults)
        XCTAssertEqual(off.undoSendSeconds, 0)
        defaults.removeObject(forKey: UndoSendDelay.storageKey)
        let unset = MailboxCoordinator(store: s, flush: FakeFlush(), outbox: Outbox(), scopeDefaults: .transient(),
                                       notificationDefaults: .transient(), focusPauseDefaults: .transient(),
                                       undoSendDefaults: defaults)
        XCTAssertEqual(unset.undoSendSeconds, UndoSendDelay.defaultSeconds)
    }

    func testSendWithZeroDelaySendsAfterNil() async throws {
        let s = try await fixture()
        let ob = Outbox()
        let c = await coordinator(s, ob, delay: 0)
        let flushesBefore = ob.flushes

        let q = try await sent(engine(s, c), .send(hello))

        XCTAssertNil(q.sendsAt)
        let sent = try XCTUnwrap(ob.new.first)
        XCTAssertNil(sent.sendAfter)
        XCTAssertNil(c.undoSendTask, "a send with no hold armed an undo window")
        XCTAssertGreaterThan(ob.flushes, flushesBefore, "afterSend did not run (it syncs, and a sync flushes)")
        // Still visible in the window: the same line a held send shows, with no Undo beside it.
        XCTAssertEqual(c.statusMessage, MailboxCoordinator.sentLine)
        XCTAssertEqual(c.statusMessage, "Message sent.")
        XCTAssertNil(c.statusAction)
    }

    /// Controller ruling: at most 100 recipients across To, Cc and Bcc, so a looping or tricked agent
    /// cannot mail a crowd in one command. Exactly 100 goes out.
    func testRecipientCap() async throws {
        let s = try await fixture()
        let ob = Outbox()
        let c = await coordinator(s, ob, delay: 5)
        let e = engine(s, c)
        func addresses(_ n: Int, _ tag: String) -> [String] { (0..<n).map { "\(tag)\($0)@q.com" } }

        let over = await e.run(.send(Compose(to: addresses(50, "t"), cc: addresses(30, "c"), bcc: addresses(21, "b"),
                                             subject: "Hi", account: "a@x.com")))
        XCTAssertEqual(code(over), .usage)
        if case .failure(let err) = over {
            XCTAssertEqual(err.message, "A scripted message can have at most 100 recipients.")
        }
        // One field holding many, comma-separated, counts each address.
        await expect(e, .send(Compose(to: [addresses(101, "t").joined(separator: ", ")], subject: "Hi",
                                      account: "a@x.com")), .usage)
        XCTAssertEqual(ob.count, 0)

        _ = try await sent(e, .send(Compose(to: addresses(50, "t"), cc: addresses(30, "c"), bcc: addresses(20, "b"),
                                            subject: "Hi", account: "a@x.com")))
        XCTAssertEqual(ob.new.count, 1)
        c.undoSendTask?.cancel()
    }

    func testSendEmptyToIsUsage() async throws {
        let s = try await fixture()
        let ob = Outbox()
        let c = await coordinator(s, ob, delay: 10)
        let e = engine(s, c)

        await expect(e, .send(Compose(cc: ["z@q.com"], subject: "Hi", account: "a@x.com")), .usage)
        await expect(e, .send(Compose(to: ["  "], subject: "Hi", account: "a@x.com")), .usage)
        XCTAssertEqual(ob.count, 0)
        XCTAssertNil(c.statusAction)
    }

    /// The account the message leaves from is the named one, and `from` is nil, which the outbox reads
    /// as that account's own address. The other account is never used.
    func testSendGoesFromTheNamedAccountsOwnAddress() async throws {
        let s = try await fixture()
        let ob = Outbox()
        let c = await coordinator(s, ob, delay: 5)
        var compose = hello
        compose.account = "B@Y.com"

        _ = try await sent(engine(s, c), .send(compose))

        let sent = try XCTUnwrap(ob.new.first)
        XCTAssertEqual(sent.accountId, b)
        XCTAssertNil(sent.from)
        c.undoSendTask?.cancel()
    }

    /// Ruling: never `newMessageDefaultAccount`. With two accounts and none named, nothing is queued.
    func testSendWithSeveralAccountsAndNoneNamedIsUsage() async throws {
        let s = try await fixture()
        let ob = Outbox()
        let c = await coordinator(s, ob, delay: 5)
        var compose = hello
        compose.account = nil

        await expect(engine(s, c), .send(compose), .usage)
        XCTAssertEqual(ob.count, 0)
    }

    func testSendWithOneAccountNeedsNoAccountFlag() async throws {
        let s = try await fixture(twoAccounts: false)
        let ob = Outbox()
        let c = await coordinator(s, ob, delay: 5)
        var compose = hello
        compose.account = nil

        _ = try await sent(engine(s, c), .send(compose))
        XCTAssertEqual(ob.new.first?.accountId, a)
        c.undoSendTask?.cancel()
    }

    func testSendUnknownAccountIsNotFound() async throws {
        let s = try await fixture()
        let ob = Outbox()
        let c = await coordinator(s, ob, delay: 5)
        var compose = hello
        compose.account = "nobody@q.com"

        await expect(engine(s, c), .send(compose), .notFound)
        XCTAssertEqual(ob.count, 0)
    }

    /// Header injection: a CR or LF in a recipient or the subject would start a new header line.
    /// `MIMEBuilder` strips them too (foundation `MIMEBuilderTests.testHeaderInjection...`), but the
    /// engine refuses rather than send a value nobody typed.
    func testLineBreaksInHeadersAreRefused() async throws {
        let s = try await fixture()
        let ob = Outbox()
        let c = await coordinator(s, ob, delay: 5)
        let e = engine(s, c)
        let hostile = [
            Compose(to: ["z@q.com"], subject: "Hi\r\nBcc: x@example.com", account: "a@x.com"),
            Compose(to: ["z@q.com"], subject: "Hi\nBcc: x@example.com", account: "a@x.com"),
            Compose(to: ["z@q.com\r\nBcc: x@example.com"], subject: "Hi", account: "a@x.com"),
            Compose(to: ["z@q.com"], cc: ["c@q.com\nBcc: x@example.com"], subject: "Hi", account: "a@x.com"),
            Compose(to: ["z@q.com"], bcc: ["c@q.com\r"], subject: "Hi", account: "a@x.com"),
            Compose(to: ["z@q.com"], subject: "Hi\u{2028}Bcc: x@example.com", account: "a@x.com"),
        ]
        for compose in hostile {
            let r = await e.run(.send(compose))
            XCTAssertEqual(code(r), .usage, "\(compose)")
            if case .failure(let err) = r {
                XCTAssertEqual(err.message, "Recipients and subject cannot contain line breaks.")
            }
        }
        XCTAssertEqual(ob.count, 0)
        // A body is not a header: line breaks there are ordinary text.
        _ = try await sent(e, .send(Compose(to: ["z@q.com"], subject: "Hi",
                                                           body: "one\r\ntwo\nBcc: x@example.com",
                                                           account: "a@x.com")))
        XCTAssertEqual(ob.new.first?.text, "one\r\ntwo\nBcc: x@example.com")
        c.undoSendTask?.cancel()
    }

    func testInvalidRecipientIsUsage() async throws {
        let s = try await fixture()
        let ob = Outbox()
        let c = await coordinator(s, ob, delay: 5)
        let e = engine(s, c)
        for bad in ["not-an-address", "z@", "@q.com", "z@q", "z@@q.com", "z q@q.com", "z@q.com, nope",
                    "Jane <jane>", "z@q..com"] {
            await expect(e, .send(Compose(to: [bad], subject: "Hi", account: "a@x.com")), .usage, bad)
            await expect(e, .send(Compose(to: ["z@q.com"], cc: [bad], subject: "Hi", account: "a@x.com")),
                         .usage, bad)
            await expect(e, .send(Compose(to: ["z@q.com"], bcc: [bad], subject: "Hi", account: "a@x.com")),
                         .usage, bad)
        }
        XCTAssertEqual(ob.count, 0)
    }

    /// Forms a person types in the compose window's fields go out as `AddressParser` reads them there.
    func testRecipientsParseAsTheComposeFieldsDo() async throws {
        let s = try await fixture()
        let ob = Outbox()
        let c = await coordinator(s, ob, delay: 5)

        _ = try await sent(engine(s, c), .send(Compose(
            to: ["\"Doe, John\" <j@q.com>, k@q.com", "Ann Lee <ann@q.com>"], cc: ["c@q.com"], bcc: ["d@q.com"],
            subject: "Hi", account: "a@x.com")))

        let sent = try XCTUnwrap(ob.new.first)
        XCTAssertEqual(AddressParser.emails(sent.to), ["j@q.com", "k@q.com", "ann@q.com"])
        XCTAssertEqual(sent.cc, "c@q.com")
        XCTAssertEqual(sent.bcc, "d@q.com")
        c.undoSendTask?.cancel()
    }

    /// A failed enqueue queued nothing: no Undo offer (no `afterSend`), and an error naming no mail data.
    func testEnqueueFailureIsFailedWithoutAfterSend() async throws {
        let s = try await fixture()
        let ob = Outbox()
        ob.shouldThrow = true
        let c = await coordinator(s, ob, delay: 10)

        let r = await engine(s, c).run(.send(hello))

        XCTAssertEqual(code(r), .failed)
        if case .failure(let err) = r {
            for secret in ["z@q.com", "Hi", "Body text", "a@x.com", a, "boom"] {
                XCTAssertFalse(err.message.contains(secret), "error names \(secret): \(err.message)")
            }
        }
        XCTAssertNil(c.statusAction, "afterSend ran for a message that was never queued")
        XCTAssertNil(c.undoSendTask)
    }

    func testSendWithNoWindowIsNotReadyAndQueuesNothing() async throws {
        let s = try await fixture()
        let ob = Outbox()

        await expect(engine(s, nil), .send(hello), .notReady)
        XCTAssertEqual(ob.count, 0)
    }

    // MARK: reply --send

    func testReplySendUsesThreading() async throws {
        let s = try await fixture()
        let ob = Outbox()
        let c = await coordinator(s, ob, delay: 10)
        let compose = Composing()

        let q = try await sent(engine(s, c, compose: compose),
            .reply(MessageID(account: "b@y.com", id: "SAME"), all: true, body: "Thanks!", send: true))

        XCTAssertEqual(q.id, "entry-1")
        XCTAssertNotNil(q.sendsAt)
        let sent = try XCTUnwrap(ob.new.first)
        XCTAssertEqual(sent.inReplyTo, "<p@q.com>")
        XCTAssertEqual(sent.references, ["<r1@q.com>", "<p@q.com>"])
        XCTAssertEqual(sent.threadId, "SAME")
        XCTAssertEqual(sent.to, "Jane <jane@q.com>")
        XCTAssertEqual(sent.subject, "Re: Hello")
        XCTAssertEqual(sent.text, "Thanks!")
        XCTAssertNil(sent.from)
        XCTAssertEqual(sent.accountId, b, "a reply leaves from the account holding the parent")
        XCTAssertEqual(try XCTUnwrap(sent.sendAfter).timeIntervalSinceNow, 10, accuracy: 1)
        // The context was read in that same account, dropping its own address.
        XCTAssertEqual(compose.replyCalls, [.init(parentID: "SAME", all: true, selfAddresses: ["b@y.com"],
                                                  accountId: b)])
        XCTAssertEqual(c.statusAction?.title, "Undo Send")
        c.undoSendTask?.cancel()
    }

    /// Final review: reply-all drops the account's aliases from the engine's own send-as seam, not from
    /// the coordinator's, which RootView sets only once the window's `.task` runs.
    func testReplyAllDropsAliasesWithoutTheWindowsSendAs() async throws {
        let s = try await fixture()
        let ob = Outbox()
        let c = await coordinator(s, ob, delay: 5)   // c.sendAs is left NoSendAs, as on a cold start
        let compose = Composing()
        let aliases = Aliases(byAccount: [b: ["b@y.com", "alias@y.com"], a: ["other@x.com"]])

        _ = try await sent(engine(s, c, compose: compose, sendAs: aliases),
                           .reply(MessageID(account: "b@y.com", id: "SAME"), all: true, body: "Hi", send: true))

        XCTAssertEqual(compose.replyCalls.first?.selfAddresses, ["b@y.com", "alias@y.com"])
        c.undoSendTask?.cancel()
    }

    /// When the aliases cannot be read, reply-all could send to the user's own aliases, so it is refused;
    /// a plain reply goes to the sender alone and does not need them.
    func testReplyAllWithUnreadableAliasesSendsNothing() async throws {
        let s = try await fixture()
        let ob = Outbox()
        let c = await coordinator(s, ob, delay: 5)
        let compose = Composing()
        let e = engine(s, c, compose: compose, sendAs: Aliases(fails: true))

        let r = await e.run(.reply(MessageID(account: "b@y.com", id: "SAME"), all: true, body: "Hi", send: true))
        XCTAssertEqual(code(r), .failed)
        XCTAssertEqual(ob.count, 0)
        XCTAssertTrue(compose.replyCalls.isEmpty)

        _ = try await sent(e, .reply(MessageID(account: "b@y.com", id: "SAME"), all: false, body: "Hi", send: true))
        XCTAssertEqual(ob.new.count, 1)
        c.undoSendTask?.cancel()
    }

    func testReplySendWithoutBodyIsUsage() async throws {
        let s = try await fixture()
        let ob = Outbox()
        let c = await coordinator(s, ob, delay: 5)
        let compose = Composing()
        let e = engine(s, c, compose: compose)

        await expect(e, .reply(MessageID(account: "a@x.com", id: "SAME"), all: false,
                                               body: nil, send: true), .usage)
        XCTAssertEqual(ob.count, 0)
        // An empty --body is a deliberate empty reply.
        _ = try await sent(e, .reply(MessageID(account: "a@x.com", id: "SAME"), all: false,
                                                    body: "", send: true))
        XCTAssertEqual(ob.new.first?.text, "")
        c.undoSendTask?.cancel()
    }

    func testReplySendAmbiguousIdQueuesNothing() async throws {
        let s = try await fixture()
        let ob = Outbox()
        let c = await coordinator(s, ob, delay: 5)
        let compose = Composing()

        let r = await engine(s, c, compose: compose).run(
            .reply(MessageID(account: nil, id: "SAME"), all: false, body: "x", send: true))

        XCTAssertEqual(code(r), .ambiguous)
        XCTAssertEqual(ob.count, 0)
        XCTAssertTrue(compose.replyCalls.isEmpty)
    }

    // MARK: send-draft

    func testSendDraftUnknownIsNotFound() async throws {
        let s = try await fixture()
        let ob = Outbox()
        let c = await coordinator(s, ob, delay: 5)
        let compose = Composing()   // resolves no draft id
        let e = engine(s, c, compose: compose)

        await expect(e, .sendDraft(MessageID(account: nil, id: "dA")), .notFound)
        await expect(e, .sendDraft(MessageID(account: nil, id: "nope")), .notFound)
        // A message that is not a draft is not sent as one, even if an id would resolve.
        compose.drafts["\(a)/SAME"] = "r-1"
        await expect(e, .sendDraft(MessageID(account: "a@x.com", id: "SAME")), .notFound)
        XCTAssertEqual(ob.count, 0)
        XCTAssertNil(c.statusAction)
    }

    func testSendDraftQueuesTheExistingDraftWithTheHold() async throws {
        let s = try await fixture()
        let ob = Outbox()
        let c = await coordinator(s, ob, delay: 10)
        let compose = Composing()
        compose.drafts["\(a)/dA"] = "r-draft-9"

        let q = try await sent(engine(s, c, compose: compose),
            .sendDraft(MessageID(account: nil, id: "dA")))

        XCTAssertEqual(q.id, "entry-2")
        XCTAssertNotNil(q.sendsAt)
        let sent = try XCTUnwrap(ob.existing.first)
        XCTAssertEqual(sent.draftId, "r-draft-9")
        XCTAssertEqual(sent.threadId, "tD")
        XCTAssertEqual(sent.toSummary, "z@q.com")
        XCTAssertEqual(sent.subject, "Draft subject")
        XCTAssertEqual(sent.accountId, a)
        XCTAssertEqual(try XCTUnwrap(sent.sendAfter).timeIntervalSinceNow, 10, accuracy: 1)
        XCTAssertTrue(ob.new.isEmpty)
        let offer = try XCTUnwrap(c.statusAction)
        XCTAssertEqual(offer.title, "Undo Send")
        offer.run()
        for _ in 0..<1000 where ob.undone.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(ob.undone, ["entry-2"])
        c.undoSendTask?.cancel()
    }

    /// Task 9 fix round 1: the id `save-draft` prints is the one `send-draft` takes, with no sync
    /// between them.
    func testSaveDraftThenSendDraftWithTheReturnedId() async throws {
        let s = try await fixture()
        let ob = Outbox()
        let c = await coordinator(s, ob, delay: 5)
        let compose = Composing()
        compose.saves = (DraftWrite(draftId: "r-new", messageId: "mNew"), "tNew", s)
        let e = engine(s, c, on: [.readOrganize, .send], compose: compose)

        let saved = await e.run(.saveDraft(Compose(to: ["z@q.com"], subject: "Later", body: "Text", account: "a@x.com")))
        guard case .success(.queued(let id, nil)) = saved else { return XCTFail("save-draft: \(saved)") }

        let q = try await sent(e, .sendDraft(MessageID(account: "a@x.com", id: id)))
        XCTAssertEqual(q.id, "entry-2")
        let sent = try XCTUnwrap(ob.existing.first)
        XCTAssertEqual(sent.draftId, "r-new")
        XCTAssertEqual(sent.threadId, "tNew")
        XCTAssertEqual(sent.accountId, a)
        c.undoSendTask?.cancel()
    }

    /// Final review: `save-draft` validates recipients and subject as `send` does, so `save-draft` then
    /// `send-draft` cannot carry a header nobody typed or an address that is not one.
    func testSaveDraftRefusesWhatSendRefuses() async throws {
        let s = try await fixture()
        let ob = Outbox()
        let c = await coordinator(s, ob, delay: 5)
        let compose = Composing()
        compose.saves = (DraftWrite(draftId: "r-new", messageId: "mNew"), "tNew", s)
        let e = engine(s, c, on: [.readOrganize], compose: compose)
        let hostile = [
            Compose(to: ["z@q.com"], subject: "Hi\r\nBcc: x@example.com", account: "a@x.com"),
            Compose(to: ["z@q.com\nBcc: x@example.com"], subject: "Hi", account: "a@x.com"),
            Compose(to: ["z@q.com"], cc: ["c@q.com\r"], subject: "Hi", account: "a@x.com"),
            Compose(to: ["z@q.com"], bcc: ["not-an-address"], subject: "Hi", account: "a@x.com"),
            Compose(to: ["z@q.com, nope"], subject: "Hi", account: "a@x.com"),
        ]
        for draft in hostile {
            await expect(e, .saveDraft(draft), .usage, "\(draft)")
        }
        XCTAssertTrue(compose.saveCalls.isEmpty, "a refused draft reached Gmail")

        // A draft may have no recipients yet; valid ones are passed as `send` formats them.
        let saved = await e.run(.saveDraft(Compose(to: ["\"Doe, John\" <j@q.com>, k@q.com"], subject: "Later",
                                                   account: "a@x.com")))
        guard case .success(.queued) = saved else { return XCTFail("save-draft: \(saved)") }
        let none = await e.run(.saveDraft(Compose(subject: "Empty", account: "a@x.com")))
        guard case .success(.queued) = none else { return XCTFail("save-draft with no recipients: \(none)") }
        XCTAssertEqual(compose.saveCalls.first, ["\"Doe, John\" <j@q.com>", "k@q.com"])
        XCTAssertEqual(compose.saveCalls.count, 2)
    }

    /// A Gmail draft id (as an older `save-draft` printed it, or as Gmail names drafts) also works,
    /// through the store's draft row, in the named account only.
    func testSendDraftAcceptsTheGmailDraftId() async throws {
        let s = try await fixture()
        try await s.upsertDraft(Draft(id: "r-draft-9", messageId: "dA", threadId: "tD", accountId: a))
        let ob = Outbox()
        let c = await coordinator(s, ob, delay: 5)
        let e = engine(s, c, compose: Composing())   // resolveDraftID knows nothing

        await expect(e, .sendDraft(MessageID(account: "b@y.com", id: "r-draft-9")), .notFound, "other account")
        XCTAssertEqual(ob.count, 0)
        let q = try await sent(e, .sendDraft(MessageID(account: nil, id: "r-draft-9")))
        XCTAssertEqual(q.id, "entry-2")
        XCTAssertEqual(ob.existing.first?.draftId, "r-draft-9")
        XCTAssertEqual(ob.existing.first?.threadId, "tD")
        c.undoSendTask?.cancel()
    }

    /// The cap holds on every send path: a draft saved with too many recipients, or a reply-all to a
    /// crowd, is refused just as `send` is.
    func testRecipientCapOnSendDraftAndReply() async throws {
        let s = try await fixture()
        let crowd = (0..<101).map { "p\($0)@q.com" }
        try await s.upsertMessages([Message(id: "dBig", threadId: "tD", toRecipients: crowd[0..<60].joined(separator: ", "),
                                            cc: crowd[60..<90].joined(separator: ", "),
                                            bcc: crowd[90...].joined(separator: ", "), subject: "Big",
                                            internalDate: Date(timeIntervalSince1970: 70), accountId: a)])
        try await s.upsertMessageLabels([MessageLabel(messageId: "dBig", labelId: "DRAFT", accountId: a)])
        let ob = Outbox()
        let c = await coordinator(s, ob, delay: 5)
        let compose = Composing()
        compose.drafts["\(a)/dBig"] = "r-big"
        compose.context = ReplyContext(to: crowd[0..<70].joined(separator: ", "),
                                       cc: crowd[70...].joined(separator: ", "), subject: "Re: Hello",
                                       inReplyTo: "<p@q.com>", references: ["<p@q.com>"], threadId: "SAME")
        let e = engine(s, c, compose: compose)

        for request in [ScriptRequest.sendDraft(MessageID(account: nil, id: "dBig")),
                        .reply(MessageID(account: "a@x.com", id: "SAME"), all: true, body: "x", send: true)] {
            let r = await e.run(request)
            XCTAssertEqual(code(r), .usage, "\(request)")
            if case .failure(let err) = r {
                XCTAssertEqual(err.message, "A scripted message can have at most 100 recipients.")
            }
        }
        XCTAssertEqual(ob.count, 0)
        XCTAssertNil(c.statusAction)
    }

    // MARK: Logging

    /// Nothing in the send path logs: the engine's one `scripting` line names the command, its level,
    /// the outcome code and a count, and nothing else.
    func testSendPathLogsNoMailData() throws {
        let scripting = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/FarnsworthUI/Scripting")
        let send = try String(contentsOf: scripting.appendingPathComponent("ScriptEngine+Send.swift"), encoding: .utf8)
        for call in ["log.", "Logger", "print(", "NSLog", "os_log"] {
            XCTAssertFalse(send.contains(call), "the send path logs (\(call))")
        }
        let engine = try String(contentsOf: scripting.appendingPathComponent("ScriptEngine.swift"), encoding: .utf8)
        let interpolations = engine.components(separatedBy: "log.notice(").dropFirst()
            .flatMap { $0.components(separatedBy: "\"\"\")").first?.components(separatedBy: "\\(").dropFirst() ?? [] }
            .map { $0.components(separatedBy: ",").first ?? "" }
        XCTAssertEqual(interpolations, ["request.name", "request.level.rawValue", "code", "count"])
        XCTAssertEqual(engine.components(separatedBy: "log.").count - 1, 1, "one log line in the engine")
    }
}
