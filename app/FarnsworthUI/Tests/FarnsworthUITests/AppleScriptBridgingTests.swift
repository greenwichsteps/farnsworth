import XCTest
@testable import FarnsworthScripting

/// GRE-655 Task 6: the pure halves of the AppleScript front door. The app's `NSScriptCommand` only reads
/// its arguments, calls `AppleScriptCommands.request`, and turns `appleScriptValue` into a descriptor, so
/// everything a script can get right or wrong is decided here, headless.
final class AppleScriptBridgingTests: XCTestCase {
    private let info = MessageInfo(account: "a@x.com", id: "m1", thread: "t1", from: "Ann <ann@q.com>",
                                   to: ["b@y.com"], cc: [], subject: nil, date: "2026-12-02T00:00:00Z",
                                   snippet: "hi", labels: ["INBOX"], unread: true, starred: false,
                                   hasAttachments: false)

    private static let messageInfoKeys: Set<String> = [
        "account", "id", "thread", "from", "to", "cc", "subject", "date", "snippet", "labels", "unread",
        "starred", "hasAttachments",
    ]

    // MARK: Results as AppleScript values

    func testMessageInfoRecordKeys() throws {
        let list = try XCTUnwrap(ScriptResult.messages([info]).appleScriptValue as? [Any])
        XCTAssertEqual(list.count, 1)
        let record = try XCTUnwrap(list.first as? [String: Any])
        XCTAssertEqual(Set(record.keys), Self.messageInfoKeys)
        XCTAssertEqual(record["account"] as? String, "a@x.com")
        XCTAssertEqual(record["to"] as? [String], ["b@y.com"])
        XCTAssertEqual(record["cc"] as? [String], [])
        XCTAssertEqual(record["unread"] as? Bool, true)
        XCTAssertEqual(record["hasAttachments"] as? Bool, false)
        XCTAssertTrue(record["subject"] is NSNull, "a missing field is missing value, so every record has every key")
    }

    func testReadMessageRecordIsInfoPlusBody() throws {
        let record = try XCTUnwrap(ScriptResult.message(MessageDetail(info: info, body: "Hello")).appleScriptValue
                                   as? [String: Any])
        XCTAssertEqual(Set(record.keys), Self.messageInfoKeys.union(["body"]))
        XCTAssertEqual(record["body"] as? String, "Hello")
        let thread = try XCTUnwrap(ScriptResult.thread([MessageDetail(info: info, body: "x")]).appleScriptValue as? [Any])
        XCTAssertEqual((thread.first as? [String: Any])?["body"] as? String, "x")
    }

    func testOtherResults() throws {
        XCTAssertTrue(ScriptResult.ok(nil).appleScriptValue is NSNull)
        XCTAssertEqual(ScriptResult.ok("done").appleScriptValue as? String, "done")
        let queued = try XCTUnwrap(ScriptResult.queued(id: "o1", sendsAt: nil).appleScriptValue as? [String: Any])
        XCTAssertEqual(Set(queued.keys), ["id", "sendsAt"])
        XCTAssertEqual(queued["id"] as? String, "o1")
        let accounts = try XCTUnwrap(ScriptResult.accounts([AccountInfo(address: "a@x.com", name: "Ann")])
            .appleScriptValue as? [Any])
        XCTAssertEqual(Set(try XCTUnwrap(accounts.first as? [String: Any]).keys), ["address", "name"])
        let labels = try XCTUnwrap(ScriptResult.labels([LabelInfo(account: "a", id: "L", name: "Work", type: "user")])
            .appleScriptValue as? [Any])
        XCTAssertEqual(Set(try XCTUnwrap(labels.first as? [String: Any]).keys), ["account", "id", "name", "type"])
        let files = try XCTUnwrap(ScriptResult.attachments([AttachmentInfo(id: "x", filename: "f", mimeType: nil,
                                                                           size: 3, savedTo: nil)])
            .appleScriptValue as? [Any])
        let file = try XCTUnwrap(files.first as? [String: Any])
        XCTAssertEqual(Set(file.keys), ["id", "filename", "mimeType", "size", "savedTo"])
        XCTAssertEqual(file["size"] as? Int, 3)
    }

    // MARK: Error numbers

    func testAppleScriptErrorNumbers() {
        XCTAssertEqual(ScriptErrorCode.permission.appleScriptErrorNumber, -10004)
        XCTAssertEqual(ScriptErrorCode.notFound.appleScriptErrorNumber, -1728)
        XCTAssertEqual(ScriptErrorCode.usage.appleScriptErrorNumber, -1708)
        XCTAssertEqual(ScriptErrorCode.notReady.appleScriptErrorNumber, -1712)
        XCTAssertEqual(ScriptErrorCode.ambiguous.appleScriptErrorNumber, -1708)
        XCTAssertEqual(ScriptErrorCode.failed.appleScriptErrorNumber, -2700)
    }

    // MARK: Friendly commands to requests

    private func request(_ name: String, _ direct: Any? = nil, _ args: [String: Any] = [:]) throws -> ScriptRequest {
        try AppleScriptCommands.request(name: name, direct: direct, arguments: args)
    }

    private func assertUsage(_ name: String, _ direct: Any? = nil, _ args: [String: Any] = [:],
                             file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try request(name, direct, args), file: file, line: line) {
            XCTAssertEqual(($0 as? ScriptError)?.code, .usage, file: file, line: line)
        }
    }

    func testOpenCommands() throws {
        XCTAssertEqual(try request("open inbox"), .open(.inbox(account: nil)))
        XCTAssertEqual(try request("open inbox", nil, ["account": "a@x.com"]), .open(.inbox(account: "a@x.com")))
        XCTAssertEqual(try request("open label", "Work", ["account": "a@x.com"]),
                       .open(.label(name: "Work", account: "a@x.com")))
        XCTAssertEqual(try request("search for", "from:ann"), .open(.search("from:ann")))
        XCTAssertEqual(try request("check mail"), .check(account: nil))
        XCTAssertEqual(try request("check mail", nil, ["account": "b@y.com"]), .check(account: "b@y.com"))
        assertUsage("open label")
        assertUsage("search for", "  ")
    }

    func testComposeCommands() throws {
        let args: [String: Any] = ["to": ["a@x.com", "b@y.com"], "cc": "c@z.com", "subject": "Hi", "body": "Text",
                                   "account": "me@x.com"]
        let compose = Compose(to: ["a@x.com", "b@y.com"], cc: ["c@z.com"], bcc: [], subject: "Hi", body: "Text",
                              account: "me@x.com")
        XCTAssertEqual(try request("make draft", nil, args), .draft(compose))
        XCTAssertEqual(try request("send message", nil, args), .send(compose))
        XCTAssertEqual(try request("make draft"), .draft(Compose()))
        XCTAssertEqual(ScriptRequest.send(compose).level, .send, "the friendly send is level 3 like the CLI's")
        assertUsage("make draft", nil, ["to": 42])
    }

    func testListAndRead() throws {
        XCTAssertEqual(try request("list messages"),
                       .list(mailbox: nil, unreadOnly: false, limit: CommandLineParser.defaultLimit, account: nil))
        XCTAssertEqual(try request("list messages", nil,
                                   ["mailbox": "Work", "unreadOnly": true, "limit": 999, "account": "a@x.com"]),
                       .list(mailbox: "Work", unreadOnly: true, limit: CommandLineParser.maxLimit, account: "a@x.com"))
        XCTAssertEqual(try request("list messages", nil, ["limit": 0]),
                       .list(mailbox: nil, unreadOnly: false, limit: 1, account: nil))
        XCTAssertEqual(try request("read message", "m1", ["account": "a@x.com"]),
                       .read(MessageID(account: "a@x.com", id: "m1")))
        assertUsage("read message")
        assertUsage("list messages", nil, ["limit": "lots"])
    }

    func testOrganizeCommands() throws {
        let m = MessageID(account: nil, id: "m1")
        XCTAssertEqual(try request("archive message", "m1"), .archive(m))
        XCTAssertEqual(try request("mark message", "m1"), .markRead(m), "read defaults to true")
        XCTAssertEqual(try request("mark message", "m1", ["read": true]), .markRead(m))
        XCTAssertEqual(try request("mark message", "m1", ["read": false]), .markUnread(m))
        XCTAssertEqual(try request("star message", "m1"), .star(m))
        XCTAssertEqual(try request("star message", "m1", ["starred": false]), .unstar(m))
        XCTAssertEqual(try request("label message", "m1", ["label": "Work"]), .label(m, label: "Work"))
        XCTAssertEqual(try request("unlabel message", "m1", ["label": "Work", "account": "a@x.com"]),
                       .unlabel(MessageID(account: "a@x.com", id: "m1"), label: "Work"))
        assertUsage("label message", "m1")
        assertUsage("archive message", "")
    }

    /// The app finds a command's name by its Apple event code (Cocoa Scripting's own name for an sdef
    /// command is derived, not the dictionary's). Every command in `Farnsworth.sdef` must have its code
    /// in the table under its dictionary name, and every friendly one must map to a request.
    func testEveryDictionaryCommandIsKnownByItsCode() throws {
        let sdef = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Farnsworth/Farnsworth.sdef")
        let doc = try XMLDocument(contentsOf: sdef)
        let commands = try doc.nodes(forXPath: "//command").compactMap { $0 as? XMLElement }
        XCTAssertEqual(commands.count, 14)
        for command in commands {
            let name = try XCTUnwrap(command.attribute(forName: "name")?.stringValue)
            let code = try XCTUnwrap(command.attribute(forName: "code")?.stringValue)
            XCTAssertEqual(code.prefix(4), "Frns", name)
            let id = code.dropFirst(4).utf8.reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
            XCTAssertEqual(AppleScriptCommands.name(eventCode: id), name, code)
            if name == "perform json" { continue }
            // Arguments a required parameter needs, so a missing one is not mistaken for an unknown command.
            do {
                _ = try request(name, "m1", ["label": "Work", "to": "a@x.com"])
            } catch {
                XCTFail("\(name) is in the dictionary but not mapped: \(error)")
            }
        }
        XCTAssertNil(AppleScriptCommands.name(eventCode: 0x7878_7878))
    }

    func testUnknownCommandIsUsage() {
        assertUsage("delete message", "m1")
        assertUsage("perform json", "{}")
    }
}
