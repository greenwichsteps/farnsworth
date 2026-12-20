import XCTest
@testable import FarnsworthScripting

final class ScriptingWireTests: XCTestCase {
    private let m = MessageID(account: "a@b.c", id: "m1")
    private let compose = Compose(to: ["a@b.c"], cc: ["c@d.e"], bcc: [], subject: "Hi", body: "x", account: "me@x.y")

    private var everyRequest: [ScriptRequest] {
        [
            .open(.inbox(account: nil)), .open(.inbox(account: "a@b.c")),
            .open(.label(name: "Work", account: nil)), .open(.search("from:x")), .open(.message(m)),
            .draft(compose), .reply(m, all: true, body: "ok", send: false),
            .reply(m, all: false, body: nil, send: true),
            .check(account: nil), .accounts, .labels(account: "a@b.c"),
            .list(mailbox: "inbox", unreadOnly: true, limit: 10, account: nil),
            .search(query: "q", limit: 25, account: nil), .read(m), .thread(m),
            .attachments(m, saveTo: "/tmp/x"), .label(m, label: "L"), .unlabel(m, label: "L"),
            .markRead(m), .markUnread(m), .star(m), .unstar(m), .archive(m), .moveToInbox(m),
            .saveDraft(compose), .send(compose), .sendDraft(m), .version,
        ]
    }

    func testLevels() {
        XCTAssertEqual(ScriptRequest.reply(m, all: false, body: nil, send: true).level, .send)
        XCTAssertEqual(ScriptRequest.reply(m, all: false, body: nil, send: false).level, .open)
        XCTAssertEqual(ScriptRequest.send(compose).level, .send)
        XCTAssertEqual(ScriptRequest.sendDraft(m).level, .send)
        for r: ScriptRequest in [.open(.inbox(account: nil)), .open(.search("x")), .draft(compose),
                                  .check(account: nil), .version] {
            XCTAssertEqual(r.level, .open, r.name)
        }
        for r: ScriptRequest in [.accounts, .labels(account: nil), .read(m), .thread(m), .archive(m),
                                  .star(m), .saveDraft(compose), .attachments(m, saveTo: nil),
                                  .markRead(m), .moveToInbox(m), .label(m, label: "L")] {
            XCTAssertEqual(r.level, .readOrganize, r.name)
        }
        XCTAssertTrue(ScriptLevel.open < .readOrganize && ScriptLevel.readOrganize < .send)
    }

    func testParseDraft() throws {
        let r = try CommandLineParser.parse(["draft", "--to", "a@b.c", "--subject", "Hi", "--body", "x"])
        XCTAssertEqual(r, .draft(Compose(to: ["a@b.c"], cc: [], bcc: [], subject: "Hi", body: "x", account: nil)))
    }

    func testParseLimitClamps() throws {
        XCTAssertEqual(try CommandLineParser.parse(["search", "q", "--limit", "999"]),
                       .search(query: "q", limit: 200, account: nil))
        XCTAssertEqual(try CommandLineParser.parse(["search", "q"]), .search(query: "q", limit: 25, account: nil))
        XCTAssertEqual(try CommandLineParser.parse(["list", "--limit", "0"]),
                       .list(mailbox: nil, unreadOnly: false, limit: 1, account: nil))
    }

    func testUnknownCommandIsUsage() {
        XCTAssertThrowsError(try CommandLineParser.parse(["frobnicate"])) { e in
            XCTAssertEqual((e as? ScriptError)?.code, .usage)
            XCTAssertEqual((e as? ScriptError)?.code.exitCode, 1)
        }
        XCTAssertThrowsError(try CommandLineParser.parse([])) { XCTAssertEqual(($0 as? ScriptError)?.code, .usage) }
    }

    func testNoTrashCommand() {
        for cmd in ["trash", "spam", "delete", "forward", "unsubscribe", "filter", "vacation", "signature"] {
            XCTAssertThrowsError(try CommandLineParser.parse([cmd, "x"]), cmd) {
                XCTAssertEqual(($0 as? ScriptError)?.code, .usage)
            }
        }
    }

    func testParseMessageCommands() throws {
        XCTAssertEqual(try CommandLineParser.parse(["archive", "m1", "--account", "a@b.c"]), .archive(m))
        XCTAssertEqual(try CommandLineParser.parse(["archive", "m1"]), .archive(MessageID(account: nil, id: "m1")))
        XCTAssertEqual(try CommandLineParser.parse(["label", "m1", "Work"]),
                       .label(MessageID(account: nil, id: "m1"), label: "Work"))
        XCTAssertEqual(try CommandLineParser.parse(["reply", "m1", "--all", "--send", "--body", "b"]),
                       .reply(MessageID(account: nil, id: "m1"), all: true, body: "b", send: true))
        XCTAssertEqual(try CommandLineParser.parse(["send-draft", "d1"]), .sendDraft(MessageID(account: nil, id: "d1")))
        XCTAssertEqual(try CommandLineParser.parse(["attachments", "m1", "--save", "/tmp"]),
                       .attachments(MessageID(account: nil, id: "m1"), saveTo: "/tmp"))
        XCTAssertEqual(try CommandLineParser.parse(["open", "message", "m1"]), .open(.message(MessageID(account: nil, id: "m1"))))
        XCTAssertEqual(try CommandLineParser.parse(["open", "label", "Work"]), .open(.label(name: "Work", account: nil)))
        XCTAssertEqual(try CommandLineParser.parse(["open", "inbox"]), .open(.inbox(account: nil)))
        XCTAssertEqual(try CommandLineParser.parse(["version"]), .version)
        XCTAssertEqual(try CommandLineParser.parse(["send", "--to", "a@b.c", "--to", "x@y.z"]),
                       .send(Compose(to: ["a@b.c", "x@y.z"], cc: [], bcc: [], subject: "", body: "", account: nil)))
    }

    func testParseErrors() {
        for args in [["archive"], ["archive", "m1", "--bogus"], ["list", "--limit", "abc"],
                     ["search"], ["label", "m1"], ["draft", "--to"]] {
            XCTAssertThrowsError(try CommandLineParser.parse(args), "\(args)") {
                XCTAssertEqual(($0 as? ScriptError)?.code, .usage)
            }
        }
    }

    func testRoundTrip() throws {
        for r in everyRequest {
            let s = try ScriptWire.encode(r)
            XCTAssertEqual(try ScriptWire.decodeRequest(s), r, s)
            XCTAssertEqual(s, try ScriptWire.encode(r), "deterministic")
        }
    }

    func testResponseRoundTrip() throws {
        let info = MessageInfo(account: "a", id: "1", thread: "t", from: "f", to: ["x"], cc: [], subject: nil,
                               date: "2026-12-02T00:00:00Z", snippet: nil, labels: ["INBOX"], unread: true,
                               starred: false, hasAttachments: false)
        let results: [ScriptResult] = [
            .ok(nil), .ok("done"), .accounts([AccountInfo(address: "a", name: nil)]),
            .labels([LabelInfo(account: "a", id: "L1", name: "Work", type: "user")]), .messages([info]),
            .message(MessageDetail(info: info, body: "hi")), .thread([MessageDetail(info: info, body: "hi")]),
            .attachments([AttachmentInfo(id: "x", filename: "f", mimeType: nil, size: 3, savedTo: nil)]),
            .queued(id: "o1", sendsAt: nil),
        ]
        for r in results {
            let s = try ScriptWire.encode(Result<ScriptResult, ScriptError>.success(r))
            XCTAssertEqual(try ScriptWire.decodeResponse(s), .success(r))
        }
        let err = ScriptError(code: .permission, message: "off")
        XCTAssertEqual(try ScriptWire.decodeResponse(try ScriptWire.encode(Result<ScriptResult, ScriptError>.failure(err))),
                       .failure(err))
    }

    func testPermissionExitCode() {
        XCTAssertEqual(ScriptError(code: .permission, message: "x").code.exitCode, 2)
        XCTAssertEqual(ScriptErrorCode.notReady.exitCode, 3)
        for c: ScriptErrorCode in [.usage, .notFound, .ambiguous, .failed] { XCTAssertEqual(c.exitCode, 1) }
    }

    func testHelpMentionsNoForbiddenCommands() {
        XCTAssertFalse(CommandLineParser.help.contains("\u{2014}"))
        XCTAssertTrue(CommandLineParser.help.contains("send-draft"))
    }
    // MARK: The command line tool (Task 7)

    /// Every CLI spelling a request can have, plus `help`, appears as a word in the help text.
    func testHelpMentionsEveryCommand() {
        let words = Set(CommandLineParser.help
            .components(separatedBy: CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-")).inverted)
            .filter { !$0.isEmpty })
        var spellings = Set(everyRequest.map(\.name))
        spellings.formUnion(["help", "inbox", "message", "--account", "--to", "--cc", "--bcc", "--subject",
                             "--body", "--limit", "--mailbox", "--save", "--all", "--send", "--unread"])
        for s in spellings.sorted() { XCTAssertTrue(words.contains(s), "help does not mention \(s)") }
    }

    func testToolPlansHelpAndVersionWithoutAnEvent() throws {
        for args in [[], ["help"], ["--help"], ["-h"]] {
            XCTAssertEqual(try CommandLineTool.plan(args, workingDirectory: "/w"), .help, "\(args)")
        }
        XCTAssertEqual(try CommandLineTool.plan(["version"], workingDirectory: "/w"), .version)
        XCTAssertEqual(try CommandLineTool.plan(["archive", "m1"], workingDirectory: "/w"),
                       .send(.archive(MessageID(account: nil, id: "m1"))))
        XCTAssertEqual(CommandLineTool.versionResult(info: ["CFBundleShortVersionString": "0.1.0", "CFBundleVersion": "7"]),
                       .ok("Farnsworth 0.1.0 (7)"))
        XCTAssertTrue(CommandLineTool.helpText(app: URL(fileURLWithPath: "/A/F.app"))
            .hasSuffix("/A/F.app/Contents/Resources/AGENTS.md"))
        XCTAssertThrowsError(try CommandLineTool.plan(["version", "x"], workingDirectory: "/w")) {
            XCTAssertEqual(($0 as? ScriptError)?.code, .usage)
        }
    }

    func testSaveFolderIsMadeAbsoluteAgainstTheCallersFolder() throws {
        func saved(_ dir: String) throws -> String? {
            guard case .send(.attachments(_, let to)) = try CommandLineTool.plan(
                ["attachments", "m1", "--save", dir], workingDirectory: "/Users/x/work") else { return "wrong plan" }
            return to
        }
        XCTAssertEqual(try saved("out"), "/Users/x/work/out")
        XCTAssertEqual(try saved("./out/"), "/Users/x/work/out")
        XCTAssertEqual(try saved("../a/./b"), "/Users/x/a/b")
        XCTAssertEqual(try saved("/var/../tmp/x"), "/tmp/x")
        XCTAssertEqual(try saved("~/Downloads"), NSHomeDirectory() + "/Downloads")
        XCTAssertEqual(try saved("."), "/Users/x/work")
        XCTAssertThrowsError(try saved("")) { XCTAssertEqual(($0 as? ScriptError)?.code, .usage) }
        guard case .send(.attachments(_, nil)) = try CommandLineTool.plan(["attachments", "m1"], workingDirectory: "/w")
        else { return XCTFail("no --save stays nil") }
    }

    func testAppleEventErrorsMapToExitCodes() {
        let denied = CommandLineTool.error(osStatus: -1743)
        XCTAssertEqual(denied.code, .permission)
        XCTAssertEqual(denied.code.exitCode, 2)
        XCTAssertEqual(denied.message,
                       "Allow your terminal to control Farnsworth in System Settings > Privacy & Security > Automation.")
        let timeout = CommandLineTool.error(osStatus: -1712)
        XCTAssertEqual(timeout.code, .notReady)
        XCTAssertEqual(timeout.code.exitCode, 3)
        let other = CommandLineTool.error(osStatus: -600)
        XCTAssertEqual(other.code, .failed)
        XCTAssertEqual(other.code.exitCode, 1)
        XCTAssertTrue(other.message.contains("-600"), other.message)
    }

    func testReplyDecoding() throws {
        for bad: String? in [nil, "", "not json", "{}", #"{"ok":{"nope":1}}"#] {
            guard case .failure(let e) = CommandLineTool.decodeReply(bad) else { return XCTFail("\(bad ?? "nil")") }
            XCTAssertEqual(e.code, .failed)
        }
        let err = ScriptError(code: .permission, message: "off")
        XCTAssertEqual(CommandLineTool.decodeReply(try ScriptWire.encode(Result<ScriptResult, ScriptError>.failure(err))),
                       .failure(err))
        XCTAssertEqual(CommandLineTool.decodeReply(try ScriptWire.encode(Result<ScriptResult, ScriptError>.success(.ok("x")))),
                       .success(.ok("x")))
    }

    func testOutputIsSortedJSON() throws {
        let out = CommandLineTool.output(.queued(id: "o1", sendsAt: nil))
        XCTAssertEqual(out, "{\n  \"id\" : \"o1\",\n  \"sendsAt\" : null\n}")
        let ok = try JSONSerialization.jsonObject(with: Data(CommandLineTool.output(.ok(nil)).utf8)) as? [String: Any]
        XCTAssertEqual(ok?["ok"] as? Bool, true)
        let list = try JSONSerialization.jsonObject(
            with: Data(CommandLineTool.output(.accounts([AccountInfo(address: "a@b.c", name: nil)])).utf8)) as? [[String: Any]]
        XCTAssertEqual(list?.first?["address"] as? String, "a@b.c")
        let err = try JSONSerialization.jsonObject(
            with: Data(CommandLineTool.output(ScriptError(code: .usage, message: "m")).utf8)) as? [String: [String: String]]
        XCTAssertEqual(err?["error"], ["code": "usage", "message": "m"])
    }

    func testContainingAppIsFoundThroughASymlink() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("cli-\(UUID().uuidString)").resolvingSymlinksInPath()
        defer { try? fm.removeItem(at: root) }
        let helpers = root.appendingPathComponent("Farnsworth.app/Contents/Helpers")
        try fm.createDirectory(at: helpers, withIntermediateDirectories: true)
        let tool = helpers.appendingPathComponent("farnsworth")
        try Data().write(to: tool)
        let bin = root.appendingPathComponent("bin")
        try fm.createDirectory(at: bin, withIntermediateDirectories: true)
        let link = bin.appendingPathComponent("farnsworth")
        try fm.createSymbolicLink(at: link, withDestinationURL: tool)

        let app = root.appendingPathComponent("Farnsworth.app").standardizedFileURL.path
        XCTAssertEqual(CommandLineTool.containingApp(executable: tool)?.path, app)
        XCTAssertEqual(CommandLineTool.containingApp(executable: link)?.path, app)
        XCTAssertNil(CommandLineTool.containingApp(executable: URL(fileURLWithPath: "/usr/local/bin/farnsworth-none")))
        XCTAssertEqual(CommandLineTool.agentsPath(app: URL(fileURLWithPath: "/A/F.app")), "/A/F.app/Contents/Resources/AGENTS.md")
    }
    // MARK: Fix round 1: the CLI's JSON is pinned to the wire types

    private func encodedKeys<T: Encodable>(_ value: T) throws -> Set<String> {
        let object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(value))
        return Set((object as? [String: Any])?.keys.map { $0 } ?? [])
    }

    private func printedRecords(_ result: ScriptResult) throws -> [[String: Any]] {
        let object = try JSONSerialization.jsonObject(with: Data(CommandLineTool.output(result).utf8))
        if let list = object as? [[String: Any]] { return list }
        return [try XCTUnwrap(object as? [String: Any])]
    }

    /// Every record the CLI prints has exactly the Codable keys of its wire type (every optional filled,
    /// since JSONEncoder leaves out nil), so a field added to a type cannot silently vanish from the CLI.
    func testPrintedRecordsHaveTheWireTypesKeys() throws {
        let info = MessageInfo(account: "a", id: "1", thread: "t", from: "f", to: ["x"], cc: ["y"], subject: "s",
                               date: "2026-12-02T00:00:00Z", snippet: "n", labels: ["INBOX"], unread: true,
                               starred: true, hasAttachments: true)
        let account = AccountInfo(address: "a", name: "A")
        let label = LabelInfo(account: "a", id: "L1", name: "Work", type: "user")
        let attachment = AttachmentInfo(id: "x", filename: "f", mimeType: "text/plain", size: 3, savedTo: "/tmp/f")
        let detail = MessageDetail(info: info, body: "hi")
        let infoKeys = try encodedKeys(info)
        XCTAssertEqual(try encodedKeys(detail), ["info", "body"], "MessageDetail gained a field; flatten it too")

        let cases: [(ScriptResult, Set<String>)] = [
            (.accounts([account]), try encodedKeys(account)),
            (.labels([label]), try encodedKeys(label)),
            (.messages([info]), infoKeys),
            (.message(detail), infoKeys.union(["body"])),
            (.thread([detail]), infoKeys.union(["body"])),
            (.attachments([attachment]), try encodedKeys(attachment)),
        ]
        for (result, keys) in cases {
            for record in try printedRecords(result) { XCTAssertEqual(Set(record.keys), keys, "\(result)") }
        }

        let queued = try JSONSerialization.jsonObject(with: JSONEncoder().encode(
            ScriptResult.queued(id: "o1", sendsAt: "2026-12-02T00:00:10Z"))) as? [String: [String: Any]]
        XCTAssertEqual(Set(try printedRecords(.queued(id: "o1", sendsAt: "x"))[0].keys),
                       Set(try XCTUnwrap(queued?["queued"]).keys))
        XCTAssertEqual(Set(try printedRecords(.ok("m"))[0].keys), ["ok", "message"])
    }

    func testTargetsOnlyFarnsworthAndPrefersItsOwnApp() {
        let mine = URL(fileURLWithPath: "/Applications/Farnsworth.app")
        let other = URL(fileURLWithPath: "/Users/x/build/Farnsworth.app")
        XCTAssertEqual(CommandLineTool.preferredIndex(bundleURLs: [other, mine], containingApp: mine), 1)
        XCTAssertEqual(CommandLineTool.preferredIndex(bundleURLs: [nil, other], containingApp: mine), 0)
        XCTAssertEqual(CommandLineTool.preferredIndex(bundleURLs: [other], containingApp: nil), 0)
        XCTAssertNil(CommandLineTool.preferredIndex(bundleURLs: [], containingApp: mine))
        XCTAssertTrue(CommandLineTool.isFarnsworth(bundleIdentifier: "com.greenwichsteps.farnsworth"))
        for id: String? in [nil, "", "com.greenwichsteps.farnsworth.cli", "com.apple.mail", "COM.greenwichsteps.farnsworth"] {
            XCTAssertFalse(CommandLineTool.isFarnsworth(bundleIdentifier: id), id ?? "nil")
        }
        XCTAssertEqual(CommandLineTool.notInsideApp.code.exitCode, 1)
        XCTAssertEqual(CommandLineTool.notFarnsworth.code.exitCode, 1)
        XCTAssertEqual(CommandLineTool.launchTimeout.code.exitCode, 3)
    }

    // MARK: Shortcuts (Task 8)

    func testShortcutsEntityIDRoundTrips() throws {
        let id = ShortcutsActions.entityID(account: "lee+work@example.com", id: "18c2f0a9b1d3e4f5")
        XCTAssertEqual(id, "lee+work@example.com/18c2f0a9b1d3e4f5")
        XCTAssertEqual(try ShortcutsActions.messageID(entityID: id),
                       MessageID(account: "lee+work@example.com", id: "18c2f0a9b1d3e4f5"))
        // An address may hold a "/" (legal in a local part); a Gmail id never does, so the last one splits.
        XCTAssertEqual(try ShortcutsActions.messageID(entityID: "a/b@c.d/m1"), MessageID(account: "a/b@c.d", id: "m1"))
        let info = MessageInfo(account: "x@y.z", id: "m9", thread: "t9", from: nil, to: [], cc: [], subject: nil,
                               date: nil, snippet: nil, labels: [], unread: false, starred: false, hasAttachments: false)
        XCTAssertEqual(ShortcutsActions.entityID(info), "x@y.z/m9")
    }

    func testShortcutsMalformedEntityIDsAreRefused() {
        for bad in ["", "/", "m1", "a@b.c/", "/m1", "a@b.c", "nobody/m1", " /m1", "a@b.c/ ", "a@b.c/m 1"] {
            XCTAssertThrowsError(try ShortcutsActions.messageID(entityID: bad), bad) { error in
                XCTAssertEqual((error as? ScriptError)?.code, .usage, bad)
            }
        }
    }

    func testShortcutsRequests() throws {
        let m = MessageID(account: "a@b.c", id: "m1")
        XCTAssertEqual(ShortcutsActions.openMailbox(account: nil), .open(.inbox(account: nil)))
        XCTAssertEqual(ShortcutsActions.openMailbox(account: "  "), .open(.inbox(account: nil)))
        XCTAssertEqual(ShortcutsActions.openMailbox(account: " a@b.c "), .open(.inbox(account: "a@b.c")))
        XCTAssertEqual(try ShortcutsActions.search("from:x"), .open(.search("from:x")))
        XCTAssertThrowsError(try ShortcutsActions.search("  "))
        XCTAssertEqual(ShortcutsActions.newMessage(to: [" a@b.c ", "", "c@d.e"], subject: nil, body: "hi", account: ""),
                       .draft(Compose(to: ["a@b.c", "c@d.e"], subject: "", body: "hi", account: nil)))
        XCTAssertEqual(ShortcutsActions.checkForMail(), .check(account: nil))
        XCTAssertEqual(ShortcutsActions.find(mailbox: nil, unreadOnly: false, limit: nil, account: nil),
                       .list(mailbox: nil, unreadOnly: false, limit: 25, account: nil))
        XCTAssertEqual(ShortcutsActions.find(mailbox: " Work ", unreadOnly: true, limit: 500, account: "a@b.c"),
                       .list(mailbox: "Work", unreadOnly: true, limit: 200, account: "a@b.c"))
        XCTAssertEqual(ShortcutsActions.find(mailbox: "", unreadOnly: false, limit: 0, account: nil),
                       .list(mailbox: nil, unreadOnly: false, limit: 1, account: nil))
        XCTAssertEqual(ShortcutsActions.mark(m, read: true), .markRead(m))
        XCTAssertEqual(ShortcutsActions.mark(m, read: false), .markUnread(m))
        XCTAssertEqual(ShortcutsActions.star(m, starred: true), .star(m))
        XCTAssertEqual(ShortcutsActions.star(m, starred: false), .unstar(m))
        XCTAssertEqual(try ShortcutsActions.label(m, name: " Work ", adding: true), .label(m, label: "Work"))
        XCTAssertEqual(try ShortcutsActions.label(m, name: "Work", adding: false), .unlabel(m, label: "Work"))
        XCTAssertThrowsError(try ShortcutsActions.label(m, name: " ", adding: true))
        let send = ShortcutsActions.send(to: ["a@b.c"], cc: nil, subject: "S", body: "B", account: "me@x.y")
        XCTAssertEqual(send, .send(Compose(to: ["a@b.c"], cc: [], subject: "S", body: "B", account: "me@x.y")))
        XCTAssertEqual(send.level, .send)
        XCTAssertEqual(ShortcutsActions.find(mailbox: nil, unreadOnly: false, limit: nil, account: nil).level, .readOrganize)
    }

    func testShortcutsResolvesOnlyWellFormedIDsWithoutReading() {
        let ids = ["lee+work@example.com/18c2f0a9", "m1", "a@b.c/", "x@y.z/m2", "nobody/m3"]
        XCTAssertEqual(ShortcutsActions.resolvableEntityIDs(ids), ["lee+work@example.com/18c2f0a9", "x@y.z/m2"])
        XCTAssertEqual(ShortcutsActions.resolvableEntityIDs([]), [])
    }
}
