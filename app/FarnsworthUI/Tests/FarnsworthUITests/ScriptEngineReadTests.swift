import XCTest
import FarnsworthScripting
@testable import FarnsworthUI
import MailStore

/// GRE-655 Task 3: the scripting engine's read commands and how it resolves accounts and ids. Two
/// accounts, `a@x.com` (the migrated "primary" row every store starts with) and `b@y.com` (id "acctB"),
/// each with an Inbox thread of its own and one message, "SAME", whose Gmail id exists in both: the
/// colliding-id fixture every account-scoped read must survive.
@MainActor
final class ScriptEngineReadTests: XCTestCase {
    let a = Account.migratedID, b = "acctB"

    final class Switches: ScriptingSwitchStore, @unchecked Sendable {
        private let lock = NSLock()
        private var on: Set<ScriptLevel>
        init(_ on: Set<ScriptLevel>) { self.on = on }
        func isOn(_ level: ScriptLevel) -> Bool {
            if level == .open { return true }
            return lock.withLock { on.contains(level) }
        }
        @discardableResult func set(_ level: ScriptLevel, on value: Bool) -> Bool {
            lock.withLock { if value { on.insert(level) } else { on.remove(level) } }
            return true
        }
    }

    struct NoAuth: DeviceOwnerAuthenticating {
        func authenticate(reason: String) async -> Bool { false }
    }

    /// Counts fetches; when `insert` is set, writes that body into the store the way the live fetcher does.
    final class Bodies: BodyFetching, @unchecked Sendable {
        private let lock = NSLock()
        private var _calls: [MessageRef] = []
        let store: MailStore?
        let insert: MessageBody?
        init(store: MailStore? = nil, insert: MessageBody? = nil) { self.store = store; self.insert = insert }
        var calls: [MessageRef] { lock.withLock { _calls } }
        func fetchBody(messageID: String, accountId: String) async {
            lock.withLock { _calls.append(MessageRef(accountId: accountId, id: messageID)) }
            if let store, var body = insert {
                body.accountId = accountId
                try? await store.setBody(body, messageID: messageID)
            }
        }
    }

    struct Files: AttachmentFetching {
        func fetchAttachment(messageID: String, accountId: String, attachmentID: String) async -> Data? {
            Data("bytes of \(attachmentID)".utf8)
        }
    }

    struct Hits: Searching {
        let refs: [MessageRef]
        func search(_ query: String, localOnly: Bool, accounts: Set<String>) async throws -> SearchOutcome {
            SearchOutcome(messages: refs.filter { accounts.contains($0.accountId) })
        }
    }

    // MARK: Fixture

    func fixture() async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertAccount(Account(id: a, email: "a@x.com", displayName: "Ann", sortIndex: 0))
        try await s.upsertAccount(Account(id: b, email: "b@y.com", displayName: "Bob", sortIndex: 1))
        var labels: [Label] = []
        for acct in [a, b] {
            for id in ["INBOX", "UNREAD", "STARRED", "IMPORTANT", "SENT", "DRAFT", "TRASH", "SPAM", "CATEGORY_SOCIAL"] {
                labels.append(Label(id: id, name: id, type: "system", accountId: acct))
            }
        }
        labels.append(Label(id: "Label_A", name: "Work", type: "user", accountId: a))
        labels.append(Label(id: "Label_B", name: "Work", type: "user", accountId: b))
        labels.append(Label(id: "Label_N", name: "Work/Clients", type: "user", accountId: a))
        try await s.upsertLabels(labels)
        try await s.upsertThreads([Thread(id: "tA", accountId: a), Thread(id: "tB", accountId: b),
                                   Thread(id: "SAME", accountId: a), Thread(id: "SAME", accountId: b)])
        try await s.upsertMessages([
            Message(id: "mA1", threadId: "tA", sender: "Old <old@q.com>", toRecipients: "a@x.com",
                    subject: "A thread", snippet: "first", internalDate: Date(timeIntervalSince1970: 100), accountId: a),
            Message(id: "mA2", threadId: "tA", sender: "New <new@q.com>", toRecipients: "a@x.com, Cy <cy@q.com>",
                    cc: "dee@q.com", subject: "Re: A thread", snippet: "second",
                    internalDate: Date(timeIntervalSince1970: 200), hasAttachments: true, accountId: a),
            Message(id: "mB1", threadId: "tB", sender: "x@q.com", subject: "B thread",
                    internalDate: Date(timeIntervalSince1970: 150), accountId: b),
            Message(id: "SAME", threadId: "SAME", subject: "A copy", internalDate: Date(timeIntervalSince1970: 50), accountId: a),
            Message(id: "SAME", threadId: "SAME", subject: "B copy", internalDate: Date(timeIntervalSince1970: 60), accountId: b),
        ])
        try await s.upsertMessageLabels(
            ["INBOX", "UNREAD"].map { MessageLabel(messageId: "mA1", labelId: $0, accountId: a) } +
            ["INBOX", "STARRED", "Label_A"].map { MessageLabel(messageId: "mA2", labelId: $0, accountId: a) } +
            ["INBOX"].map { MessageLabel(messageId: "mB1", labelId: $0, accountId: b) } +
            [MessageLabel(messageId: "SAME", labelId: "Label_A", accountId: a),
             MessageLabel(messageId: "SAME", labelId: "Label_B", accountId: b)])
        return s
    }

    func engine(_ s: MailStore, on: Set<ScriptLevel> = [.readOrganize], bodies: any BodyFetching = NoBodyFetch(),
                search: any Searching = NoSearch(), attachments: any AttachmentFetching = Files()) -> ScriptEngine {
        ScriptEngine(
            consent: ScriptingConsent(store: Switches(on), auth: NoAuth()),
            seams: .init(store: s, compose: NoComposing(), bodies: bodies,
                         attachments: attachments, search: search),
            mailbox: { nil })
    }

    func value(_ r: Result<ScriptResult, ScriptError>, file: StaticString = #filePath, line: UInt = #line) -> ScriptResult? {
        switch r {
        case .success(let v): return v
        case .failure(let e): XCTFail("unexpected error \(e)", file: file, line: line); return nil
        }
    }

    func code(_ r: Result<ScriptResult, ScriptError>) -> ScriptErrorCode? {
        if case .failure(let e) = r { return e.code }
        return nil
    }

    // MARK: Permission

    func testReadNeedsSwitch() async throws {
        let s = try await fixture()
        let bodies = Bodies()
        let e = engine(s, on: [], bodies: bodies)
        for request in [ScriptRequest.accounts, .read(MessageID(account: "a@x.com", id: "mA1")),
                        .list(mailbox: nil, unreadOnly: false, limit: 25, account: nil)] {
            let r = await e.run(request)
            guard case .failure(let err) = r else { return XCTFail("\(request.name) ran with the switch off") }
            XCTAssertEqual(err.code, .permission)
            XCTAssertTrue(err.message.contains("Let other apps read and organize my mail"), err.message)
        }
        XCTAssertEqual(bodies.calls.count, 0)
    }

    // MARK: Accounts and labels

    func testAccountsListsAddresses() async throws {
        let r = await engine(try await fixture()).run(.accounts)
        XCTAssertEqual(value(r), .accounts([AccountInfo(address: "a@x.com", name: "Ann"),
                                            AccountInfo(address: "b@y.com", name: "Bob")]))
    }

    /// Task 6 ruling: the migrated "primary" row a fresh store holds has no address until an account
    /// signs in. It is not an account a script can use, so it is never listed, and a store holding only
    /// it is "no account": not ready, with the one fix there is.
    func testPlaceholderAccountAloneIsNotReady() async throws {
        let s = try MailStore()
        let e = engine(s)
        for request in [ScriptRequest.accounts, .labels(account: nil),
                        .list(mailbox: nil, unreadOnly: false, limit: 25, account: nil),
                        .read(MessageID(account: nil, id: "m1")), .saveDraft(Compose(to: ["x@q.com"]))] {
            let r = await e.run(request)
            guard case .failure(let err) = r else { XCTFail("\(request.name) ran with no account"); continue }
            XCTAssertEqual(err.code, .notReady, request.name)
            XCTAssertEqual(err.message, "Add a Gmail account in Farnsworth first.", request.name)
        }
    }

    func testPlaceholderAccountIsHiddenBesideARealOne() async throws {
        let s = try MailStore()
        try await s.upsertAccount(Account(id: b, email: "b@y.com", displayName: "Bob", sortIndex: 1))
        let e = engine(s)
        let listed = await e.run(.accounts)
        XCTAssertEqual(value(listed), .accounts([AccountInfo(address: "b@y.com", name: "Bob")]))
        // Its opaque id is not an address a script may name.
        let byID = await e.run(.labels(account: Account.migratedID))
        XCTAssertEqual(code(byID), .notFound)
        // With the placeholder hidden, the one real account is "the only one".
        let saved = await e.run(.saveDraft(Compose(to: ["x@q.com"])))
        XCTAssertNotEqual(code(saved), .usage, "the placeholder counted as a second account")
    }

    /// The app's bridge says WHY there is no mailbox (no account at all) by throwing from `mailbox`;
    /// the engine passes that error on rather than replacing it with its generic not-ready message.
    func testMailboxErrorReachesTheCaller() async throws {
        let s = try await fixture()
        let noAccount = ScriptError(code: .notReady, message: "Add a Gmail account in Farnsworth first.")
        let e = ScriptEngine(
            consent: ScriptingConsent(store: Switches([.readOrganize]), auth: NoAuth()),
            seams: .init(store: s, compose: NoComposing(), bodies: NoBodyFetch(), attachments: Files(),
                         search: NoSearch()),
            mailbox: { throw noAccount })
        let r = await e.run(.archive(MessageID(account: nil, id: "mA1")))
        XCTAssertEqual(r, .failure(noAccount))
    }

    /// Review Focus 2, cold launch: the app's bridge may wait up to 30 s for a window to build the seams.
    /// A request whose switch is off must be refused at once, without waiting and without loading them.
    func testSwitchOffIsRefusedBeforeSeamsAreLoaded() async throws {
        var loads = 0
        let e = ScriptEngine(
            consent: ScriptingConsent(store: Switches([]), auth: NoAuth()),
            loadSeams: { loads += 1; return nil },
            mailbox: { nil })
        for request in [ScriptRequest.accounts, .archive(MessageID(account: nil, id: "m1")),
                        .send(Compose(to: ["x@q.com"]))] {
            let r = await e.run(request)
            XCTAssertEqual(code(r), .permission, request.name)
        }
        XCTAssertEqual(loads, 0, "the seams were loaded for a refused request")
    }

    func testNoSeamsIsNotReady() async throws {
        var loads = 0
        let e = ScriptEngine(
            consent: ScriptingConsent(store: Switches([.readOrganize]), auth: NoAuth()),
            loadSeams: { loads += 1; return nil },
            mailbox: { nil })
        let r = await e.run(.accounts)
        XCTAssertEqual(code(r), .notReady)
        XCTAssertEqual(loads, 1)
    }

    /// Level-1 errors are redacted while the read switch is off, but "add an account" names nothing in
    /// the mailbox, so a script that opens the Inbox on a fresh install is told the one fix there is.
    func testNoAccountIsNotRedactedForLevelOne() async throws {
        let e = ScriptEngine(
            consent: ScriptingConsent(store: Switches([]), auth: NoAuth()),
            seams: .init(store: try MailStore(), compose: NoComposing(), bodies: NoBodyFetch(), attachments: Files(),
                         search: NoSearch()),
            mailbox: { throw ScriptEngine.noAccount })
        let r = await e.run(.open(.inbox(account: nil)))
        XCTAssertEqual(r, .failure(ScriptEngine.noAccount))
    }

    func testLabelsAreUserAndMainSystemOnesForTheNamedAccount() async throws {
        let r = await engine(try await fixture()).run(.labels(account: "B@Y.com"))
        guard case .labels(let labels) = value(r) else { return XCTFail() }
        XCTAssertEqual(Set(labels.map(\.account)), ["b@y.com"])
        XCTAssertEqual(Set(labels.map(\.id)), ["INBOX", "STARRED", "IMPORTANT", "SENT", "DRAFT", "Label_B"])
    }

    func testUnknownAccountIsNotFound() async throws {
        let r = await engine(try await fixture()).run(.labels(account: "z@z.com"))
        XCTAssertEqual(code(r), .notFound)
    }

    // MARK: list

    func testListInboxOnlyNamedAccount() async throws {
        let e = engine(try await fixture())
        let r = await e.run(.list(mailbox: nil, unreadOnly: false, limit: 25, account: "a@x.com"))
        guard case .messages(let rows) = value(r) else { return XCTFail() }
        XCTAssertEqual(rows.map(\.thread), ["tA"])
        XCTAssertFalse(rows.contains { $0.account == "b@y.com" })
        let newest = try XCTUnwrap(rows.first)
        XCTAssertEqual(newest.id, "mA2", "one row per thread, built from its newest message")
        XCTAssertEqual(newest.from, "New <new@q.com>")
        XCTAssertEqual(newest.to, ["a@x.com", "Cy <cy@q.com>"])
        XCTAssertEqual(newest.cc, ["dee@q.com"])
        XCTAssertEqual(newest.date, "1970-01-01T00:03:20Z")
        XCTAssertTrue(newest.hasAttachments)
        XCTAssertTrue(newest.starred)
        XCTAssertTrue(newest.unread, "the thread holds an unread message")
        XCTAssertTrue(newest.labels.contains("Work"), "labels by name")

        let both = await e.run(.list(mailbox: "Inbox", unreadOnly: false, limit: 25, account: nil))
        guard case .messages(let all) = value(both) else { return XCTFail() }
        XCTAssertEqual(Set(all.map(\.account)), ["a@x.com", "b@y.com"])
    }

    func testListUnreadOnly() async throws {
        let r = await engine(try await fixture()).run(.list(mailbox: nil, unreadOnly: true, limit: 25, account: nil))
        guard case .messages(let rows) = value(r) else { return XCTFail() }
        XCTAssertEqual(rows.map(\.thread), ["tA"])
    }

    func testListByLabelNameInEachAccount() async throws {
        let e = engine(try await fixture())
        let r = await e.run(.list(mailbox: "work", unreadOnly: false, limit: 25, account: nil))
        guard case .messages(let rows) = value(r) else { return XCTFail() }
        XCTAssertEqual(Set(rows.map { "\($0.account) \($0.thread)" }), ["a@x.com tA", "a@x.com SAME", "b@y.com SAME"])
        let none = await e.run(.list(mailbox: "Nope", unreadOnly: false, limit: 25, account: nil))
        XCTAssertEqual(code(none), .notFound)
    }

    func testListClampsLimit() async throws {
        let s = try await fixture()
        var messages: [Message] = []
        var links: [MessageLabel] = []
        for i in 0..<230 {
            messages.append(Message(id: "bulk\(i)", threadId: "bulk\(i)", subject: "n",
                                    internalDate: Date(timeIntervalSince1970: 1_000 + Double(i)), accountId: a))
            links.append(MessageLabel(messageId: "bulk\(i)", labelId: "INBOX", accountId: a))
        }
        try await s.upsertThreads((0..<230).map { Thread(id: "bulk\($0)", accountId: a) })
        try await s.upsertMessages(messages)
        try await s.upsertMessageLabels(links)
        let e = engine(s)
        let big = await e.run(.list(mailbox: nil, unreadOnly: false, limit: 5_000, account: "a@x.com"))
        guard case .messages(let rows) = value(big) else { return XCTFail() }
        XCTAssertEqual(rows.count, 200)
        let small = await e.run(.list(mailbox: nil, unreadOnly: false, limit: 0, account: "a@x.com"))
        guard case .messages(let one) = value(small) else { return XCTFail() }
        XCTAssertEqual(one.count, 1)
    }

    // MARK: Resolution

    func testAmbiguousIdAcrossAccounts() async throws {
        let s = try await fixture()
        let e = engine(s, bodies: Bodies(store: s, insert: MessageBody(messageId: "", plain: "x")))
        let r = await e.run(.read(MessageID(account: nil, id: "SAME")))
        XCTAssertEqual(code(r), .ambiguous)
        let named = await e.run(.read(MessageID(account: "b@y.com", id: "SAME")))
        guard case .message(let detail) = value(named) else { return XCTFail() }
        XCTAssertEqual(detail.info.subject, "B copy")
        XCTAssertEqual(detail.info.account, "b@y.com")
        let missing = await e.run(.read(MessageID(account: nil, id: "nope")))
        XCTAssertEqual(code(missing), .notFound)
        let wrongAccount = await e.run(.read(MessageID(account: "b@y.com", id: "mA1")))
        XCTAssertEqual(code(wrongAccount), .notFound, "a named account never reads the other's mail")
    }

    // MARK: read and thread

    func testReadFetchesMissingBody() async throws {
        let s = try await fixture()
        let bodies = Bodies(store: s, insert: MessageBody(messageId: "", plain: "Hello from Gmail"))
        let r = await engine(s, bodies: bodies).run(.read(MessageID(account: nil, id: "mA1")))
        guard case .message(let detail) = value(r) else { return XCTFail() }
        XCTAssertEqual(detail.body, "Hello from Gmail")
        XCTAssertEqual(bodies.calls, [MessageRef(accountId: a, id: "mA1")])
        XCTAssertTrue(detail.info.unread)
        XCTAssertFalse(detail.info.starred)
    }

    /// The fetch leaves no body row (offline, Gmail refused): not an empty message, a failure.
    func testReadFailsWhenBodyFetchLeavesNoBody() async throws {
        let s = try await fixture()
        let bodies = Bodies()
        let e = engine(s, bodies: bodies)
        let r = await e.run(.read(MessageID(account: "a@x.com", id: "mA1")))
        guard case .failure(let err) = r else { return XCTFail("read succeeded with no body") }
        XCTAssertEqual(err.code, .failed)
        XCTAssertEqual(err.message, "Farnsworth could not fetch the message text.")
        let t = await e.run(.thread(MessageID(account: "a@x.com", id: "tA")))
        guard case .failure(let terr) = t else { return XCTFail("thread succeeded with no body") }
        XCTAssertEqual(terr.code, .failed)
        XCTAssertEqual(terr.message, "Farnsworth could not fetch the message text.")
    }

    /// A stored body row with no text is a message that has none: success, empty.
    func testReadOfGenuinelyEmptyBodyIsSuccess() async throws {
        let s = try await fixture()
        let bodies = Bodies(store: s, insert: MessageBody(messageId: "", html: nil, plain: nil))
        let e = engine(s, bodies: bodies)
        let r = await e.run(.read(MessageID(account: "a@x.com", id: "mA1")))
        guard case .message(let detail) = value(r) else { return XCTFail() }
        XCTAssertEqual(detail.body, "")
        let t = await e.run(.thread(MessageID(account: "a@x.com", id: "tA")))
        guard case .thread(let msgs) = value(t) else { return XCTFail() }
        XCTAssertEqual(msgs.map(\.body), ["", ""])
    }

    func testReadFallsBackToHTMLText() async throws {
        let s = try await fixture()
        try await s.setBody(MessageBody(messageId: "mA2", html: "<p>Hi <b>there</b></p>", plain: "", accountId: a),
                            messageID: "mA2")
        let bodies = Bodies()
        let r = await engine(s, bodies: bodies).run(.read(MessageID(account: "a@x.com", id: "mA2")))
        guard case .message(let detail) = value(r) else { return XCTFail() }
        XCTAssertEqual(detail.body, "Hi there")
        XCTAssertEqual(bodies.calls.count, 0, "a stored body is not fetched again")
    }

    func testThreadIsEveryMessageOldestFirst() async throws {
        let s = try await fixture()
        let bodies = Bodies(store: s, insert: MessageBody(messageId: "", plain: "x"))
        let e = engine(s, bodies: bodies)
        let byMessage = await e.run(.thread(MessageID(account: nil, id: "mA2")))
        guard case .thread(let msgs) = value(byMessage) else { return XCTFail() }
        XCTAssertEqual(msgs.map(\.info.id), ["mA1", "mA2"])
        let byThread = await e.run(.thread(MessageID(account: nil, id: "tA")))
        guard case .thread(let again) = value(byThread) else { return XCTFail() }
        XCTAssertEqual(again.map(\.info.id), ["mA1", "mA2"], "a thread id from list output works too")
    }

    // MARK: search

    func testSearchReturnsHitsInTheNamedAccount() async throws {
        let s = try await fixture()
        let hits = Hits(refs: [MessageRef(accountId: b, id: "SAME"), MessageRef(accountId: a, id: "mA1")])
        let e = engine(s, search: hits)
        let r = await e.run(.search(query: "copy", limit: 25, account: "b@y.com"))
        guard case .messages(let rows) = value(r) else { return XCTFail() }
        XCTAssertEqual(rows.map { "\($0.account) \($0.subject ?? "")" }, ["b@y.com B copy"])
        let all = await e.run(.search(query: "copy", limit: 1, account: nil))
        guard case .messages(let capped) = value(all) else { return XCTFail() }
        XCTAssertEqual(capped.count, 1)
    }

    // MARK: attachments

    func testAttachmentsSkipInlineAndDoNotOverwrite() async throws {
        let s = try await fixture()
        try await s.upsertAttachment(Attachment(id: "att1", messageId: "mA2", filename: "a.pdf",
                                                mimeType: "application/pdf", size: 10, accountId: a))
        try await s.upsertAttachment(Attachment(id: "inline-img", messageId: "mA2", filename: "logo.png",
                                                mimeType: "image/png", size: 5, accountId: a))
        let dir = try tempFolder()
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data("keep me".utf8).write(to: dir.appendingPathComponent("a.pdf"))

        let e = engine(s)
        let listed = await e.run(.attachments(MessageID(account: nil, id: "mA2"), saveTo: nil))
        XCTAssertEqual(value(listed), .attachments([AttachmentInfo(id: "att1", filename: "a.pdf",
                                                                   mimeType: "application/pdf", size: 10, savedTo: nil)]))

        let r = await e.run(.attachments(MessageID(account: nil, id: "mA2"), saveTo: dir.path))
        guard case .attachments(let saved) = value(r) else { return XCTFail() }
        let expected = dir.appendingPathComponent("a 2.pdf").path
        XCTAssertEqual(saved.map(\.savedTo), [expected])
        XCTAssertEqual(try String(contentsOf: dir.appendingPathComponent("a.pdf"), encoding: .utf8), "keep me")
        XCTAssertEqual(try String(contentsOfFile: expected, encoding: .utf8), "bytes of att1")
        XCTAssertNotNil(quarantine(URL(fileURLWithPath: expected)), "a saved attachment is quarantined")
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("logo.png").path))

        let missing = await e.run(.attachments(MessageID(account: nil, id: "mA2"),
                                               saveTo: dir.appendingPathComponent("nope").path))
        XCTAssertEqual(code(missing), .usage)
    }

    // MARK: Fix round 1

    /// A fresh temp folder, symlinks resolved (`/var` is `/private/var`), since saved paths are reported resolved.
    func tempFolder() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("script-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.resolvingSymlinksInPath()
    }

    func quarantine(_ url: URL) -> String? {
        let size = getxattr(url.path, "com.apple.quarantine", nil, 0, 0, 0)
        guard size > 0 else { return nil }
        var buffer = [UInt8](repeating: 0, count: size)
        guard getxattr(url.path, "com.apple.quarantine", &buffer, size, 0, 0) == size else { return nil }
        return String(decoding: buffer, as: UTF8.self)
    }

    /// The id is a MESSAGE in one account and a THREAD in the other: with no account named that is two
    /// accounts, so ambiguous, whichever reading the first account matched.
    func testThreadIdAmbiguousWhenMessageInOneAccountAndThreadInOther() async throws {
        let s = try await fixture()
        try await s.upsertThreads([Thread(id: "tX", accountId: a), Thread(id: "X", accountId: b)])
        try await s.upsertMessages([
            Message(id: "X", threadId: "tX", subject: "A has message X", internalDate: Date(timeIntervalSince1970: 10), accountId: a),
            Message(id: "mBX", threadId: "X", subject: "B has thread X", internalDate: Date(timeIntervalSince1970: 11), accountId: b),
        ])
        let e = engine(s, bodies: Bodies(store: s, insert: MessageBody(messageId: "", plain: "x")))
        let r = await e.run(.thread(MessageID(account: nil, id: "X")))
        XCTAssertEqual(code(r), .ambiguous)
        let named = await e.run(.thread(MessageID(account: "b@y.com", id: "X")))
        guard case .thread(let msgs) = value(named) else { return XCTFail() }
        XCTAssertEqual(msgs.map(\.info.id), ["mBX"])
    }

    func testSavedNamesAreCleaned() async throws {
        let s = try await fixture()
        let names = ["in\u{202E}fdp.exe", "a\nb.txt", ".bashrc", "x/y:z.txt", "..."]
        for (i, name) in names.enumerated() {
            try await s.upsertAttachment(Attachment(id: "f\(i)", messageId: "mA2", filename: name, accountId: a))
        }
        let dir = try tempFolder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let r = await engine(s).run(.attachments(MessageID(account: nil, id: "mA2"), saveTo: dir.path))
        guard case .attachments(let saved) = value(r) else { return XCTFail() }
        let files = Set(saved.compactMap { $0.savedTo.map { URL(fileURLWithPath: $0).lastPathComponent } })
        XCTAssertEqual(files, ["infdp.exe", "ab.txt", "bashrc", "x-y-z.txt", "attachment"])
        for path in saved.compactMap(\.savedTo) {
            XCTAssertEqual(URL(fileURLWithPath: path).deletingLastPathComponent().path, dir.path)
        }
    }

    func testHTMLTextIsCappedAndFast() async throws {
        // Unclosed `<style>` blocks: a lazy "up to </style>" regex tried at every one scans to the end each time.
        let hostile = String(repeating: "<style>", count: 300_000)
        let start = Date()
        let text = await ReceivedMailText.text(hostile)
        XCTAssertLessThan(Date().timeIntervalSince(start), 3)
        XCTAssertEqual(text, "")

        let long = String(repeating: "a", count: ReceivedMailText.maxHTMLBytes) + "TAILMARK"
        let capped = await ReceivedMailText.text(long)
        XCTAssertFalse(capped.contains("TAILMARK"), "input past the cap is not read")

        let html = "<head><title>t</title></head><p>Hi&nbsp;<b>there</b> &amp; &lt;you&gt;</p><div>line&#33;</div>"
            + "<script>alert(1)</script><br>x&#x41;"
        let plain = await ReceivedMailText.text(html)
        XCTAssertEqual(plain, "Hi there & <you>\nline!\nxA")
    }

    func testSaveFolderRefusals() throws {
        let root = try tempFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let fm = FileManager.default
        let library = root.appendingPathComponent("Library")
        for sub in ["Library/LaunchAgents", ".hidden", "Tool.app/Contents", "ok"] {
            try fm.createDirectory(at: root.appendingPathComponent(sub), withIntermediateDirectories: true)
        }
        try fm.createSymbolicLink(at: root.appendingPathComponent("link"),
                                  withDestinationURL: root.appendingPathComponent("Library/LaunchAgents"))

        func refused(_ sub: String, file: StaticString = #filePath, line: UInt = #line) {
            XCTAssertThrowsError(try ScriptEngine.existingFolder(root.appendingPathComponent(sub).path, library: library),
                                 sub, file: file, line: line) { error in
                XCTAssertEqual((error as? ScriptError)?.code, .usage, file: file, line: line)
            }
        }
        refused("Library")
        refused("Library/LaunchAgents")
        refused(".hidden")
        refused("Tool.app/Contents")
        refused("link")
        refused("ok/../.hidden")
        // The default APFS volume ignores case, so these name the same on-disk Library folder.
        refused("library/LaunchAgents")
        refused("LIBRARY")
        XCTAssertEqual(try ScriptEngine.existingFolder(root.appendingPathComponent("ok").path, library: library).path,
                       root.appendingPathComponent("ok").path)
        XCTAssertThrowsError(try ScriptEngine.existingFolder("relative/dir", library: library))
    }

    /// The same Library reached through the `/System/Volumes/Data` firmlink is still the Library: the
    /// refusal compares file identity, not spelling.
    func testLibraryRefusedThroughDataVolumeAlias() throws {
        let root = try tempFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = root.appendingPathComponent("Library")
        try FileManager.default.createDirectory(at: library.appendingPathComponent("LaunchAgents"),
                                                withIntermediateDirectories: true)
        // `realpath`, not `resolvingSymlinksInPath`: Foundation spells /private/var as /var, which has no
        // Data-volume twin.
        let real = try XCTUnwrap(realpath(library.path, nil).map { p in defer { free(p) }; return String(cString: p) })
        let alias = "/System/Volumes/Data" + real + "/LaunchAgents"
        guard FileManager.default.fileExists(atPath: alias) else { throw XCTSkip("no Data-volume alias for \(alias)") }
        XCTAssertThrowsError(try ScriptEngine.existingFolder(alias, library: library)) { error in
            XCTAssertEqual((error as? ScriptError)?.code, .usage)
        }
        XCTAssertThrowsError(try ScriptEngine.existingFolder(library.appendingPathComponent("LaunchAgents").path,
                                                             library: URL(fileURLWithPath: "/System/Volumes/Data" + real)))
        // The check itself, on spellings that were never resolved: identity, not text.
        let agents = URL(fileURLWithPath: real + "/LaunchAgents")
        XCTAssertTrue(ScriptEngine.isWithin(URL(fileURLWithPath: alias), library))
        XCTAssertTrue(ScriptEngine.isWithin(agents, URL(fileURLWithPath: "/System/Volumes/Data" + real)))
        XCTAssertTrue(ScriptEngine.isWithin(URL(fileURLWithPath: real.replacingOccurrences(of: "/Library", with: "/library")
                                                + "/LaunchAgents"), library))
        XCTAssertTrue(ScriptEngine.isWithin(URL(fileURLWithPath: real.replacingOccurrences(of: "/Library", with: "/LIBRARY")),
                                            library))
        XCTAssertFalse(ScriptEngine.isWithin(root, library))
        XCTAssertFalse(ScriptEngine.isWithin(agents, root.appendingPathComponent("NoSuchLibrary")))
    }

    func testSavedNameStripsInterleavedDotsAndSpaces() {
        XCTAssertEqual(ScriptEngine.savedName(". .zshenv"), "zshenv")
        XCTAssertEqual(ScriptEngine.savedName(".. . .bashrc"), "bashrc")
        XCTAssertEqual(ScriptEngine.savedName(".\u{0301}profile"), "profile")
        XCTAssertEqual(ScriptEngine.savedName("report .pdf "), "report .pdf")
        XCTAssertEqual(ScriptEngine.savedName(". . ."), "attachment")
    }
}
