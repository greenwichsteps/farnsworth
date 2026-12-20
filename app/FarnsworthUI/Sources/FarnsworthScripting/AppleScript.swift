import Foundation

// GRE-655 Task 6: the AppleScript dictionary's friendly commands, as plain values. The app's
// `NSScriptCommand` reads its arguments, asks `AppleScriptCommands.request` for the request, and turns
// `ScriptResult.appleScriptValue` into a descriptor; nothing else about AppleScript lives in the app, so
// all of it is tested headless here. Every request still goes through `ScriptEngine.run`, the only
// permission check there is: a friendly `send message` is the same level 3 request as the CLI's `send`.

extension ScriptErrorCode {
    /// The error number an AppleScript `on error number n` sees. Permission is "privilege violation";
    /// ambiguous is a usage error, since the caller must name an account; failed is the generic one.
    public var appleScriptErrorNumber: Int {
        switch self {
        case .permission: -10004
        case .notFound: -1728
        case .usage, .ambiguous: -1708
        case .notReady: -1712
        case .failed: -2700
        }
    }
}

extension ScriptResult {
    /// The result as AppleScript sees it: records are `[String: Any]` keyed by the JSON field names
    /// (`MessageInfo`'s, with `body` added for a read message), lists are `[Any]`, and a missing value is
    /// `NSNull`, so every record of a kind has every key.
    public var appleScriptValue: Any {
        switch self {
        case .ok(let text): text.map { $0 as Any } ?? NSNull()
        case .accounts(let v): v.map { ["address": $0.address, "name": Self.value($0.name)] as [String: Any] }
        case .labels(let v):
            v.map { ["account": $0.account, "id": $0.id, "name": $0.name, "type": $0.type] as [String: Any] }
        case .messages(let v): v.map(Self.record)
        case .message(let detail): Self.record(detail)
        case .thread(let v): v.map(Self.record)
        case .attachments(let v):
            v.map {
                ["id": $0.id, "filename": Self.value($0.filename), "mimeType": Self.value($0.mimeType),
                 "size": Self.value($0.size), "savedTo": Self.value($0.savedTo)] as [String: Any]
            }
        case .queued(let id, let sendsAt): ["id": id, "sendsAt": Self.value(sendsAt)] as [String: Any]
        }
    }

    private static func value<T>(_ optional: T?) -> Any { optional.map { $0 as Any } ?? NSNull() }

    private static func record(_ info: MessageInfo) -> [String: Any] {
        [
            "account": info.account, "id": info.id, "thread": info.thread, "from": value(info.from),
            "to": info.to, "cc": info.cc, "subject": value(info.subject), "date": value(info.date),
            "snippet": value(info.snippet), "labels": info.labels, "unread": info.unread,
            "starred": info.starred, "hasAttachments": info.hasAttachments,
        ]
    }

    private static func record(_ detail: MessageDetail) -> [String: Any] {
        var r = record(detail.info)
        r["body"] = detail.body
        return r
    }
}

/// The friendly commands of `Farnsworth.sdef`, by their dictionary names. The argument keys are the
/// sdef's cocoa keys. Each command maps to exactly one `ScriptRequest`.
public enum AppleScriptCommands {
    /// The dictionary name of each command, by the event id half of its sdef code (the class half is
    /// always 'Frns'). The app looks commands up here rather than by Cocoa Scripting's `commandName`,
    /// which Cocoa derives from the sdef name in its own way.
    private static let byEventCode: [String: String] = [
        "Perf": "perform json", "OpIn": "open inbox", "OpLb": "open label", "Srch": "search for",
        "Chck": "check mail", "MkDr": "make draft", "SnMs": "send message", "LsMs": "list messages",
        "RdMs": "read message", "ArMs": "archive message", "MkMs": "mark message", "StMs": "star message",
        "LbMs": "label message", "UlMs": "unlabel message",
    ]

    public static func name(eventCode: UInt32) -> String? {
        let bytes = [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: eventCode >> $0) }
        guard let code = String(bytes: bytes, encoding: .macOSRoman) else { return nil }
        return byEventCode[code]
    }

    public static func request(name: String, direct: Any?, arguments: [String: Any]) throws -> ScriptRequest {
        let args = Arguments(values: arguments)
        switch name {
        case "open inbox": return .open(.inbox(account: try args.text("account")))
        case "open label":
            return .open(.label(name: try required(direct, "a label name"), account: try args.text("account")))
        case "search for": return .open(.search(try required(direct, "what to search for")))
        case "check mail": return .check(account: try args.text("account"))
        case "make draft": return .draft(try args.compose())
        case "send message": return .send(try args.compose())
        case "list messages":
            let limit = try args.integer("limit") ?? CommandLineParser.defaultLimit
            return .list(mailbox: try args.text("mailbox"), unreadOnly: try args.flag("unreadOnly") ?? false,
                         limit: min(max(limit, 1), CommandLineParser.maxLimit), account: try args.text("account"))
        case "read message": return .read(try message(direct, args))
        case "archive message": return .archive(try message(direct, args))
        case "mark message":
            let ref = try message(direct, args)
            return try args.flag("read") ?? true ? .markRead(ref) : .markUnread(ref)
        case "star message":
            let ref = try message(direct, args)
            return try args.flag("starred") ?? true ? .star(ref) : .unstar(ref)
        case "label message":
            return .label(try message(direct, args), label: try required(args.text("label"), "a label name"))
        case "unlabel message":
            return .unlabel(try message(direct, args), label: try required(args.text("label"), "a label name"))
        default:
            throw ScriptError(code: .usage, message: "Farnsworth has no command \(name).")
        }
    }

    private static func message(_ direct: Any?, _ args: Arguments) throws -> MessageID {
        MessageID(account: try args.text("account"), id: try required(direct, "a message id"))
    }

    /// A non-blank string, or a usage error saying what was missing.
    private static func required(_ value: Any?, _ what: String) throws -> String {
        guard let text = value as? String, !text.trimmingCharacters(in: .whitespaces).isEmpty else {
            throw ScriptError(code: .usage, message: "Give \(what).")
        }
        return text
    }

    private struct Arguments {
        let values: [String: Any]

        func text(_ key: String) throws -> String? {
            guard let value = values[key] else { return nil }
            guard let text = value as? String else {
                throw ScriptError(code: .usage, message: "The \(key) parameter must be text.")
            }
            return text
        }

        func flag(_ key: String) throws -> Bool? {
            guard let value = values[key] else { return nil }
            guard let flag = value as? Bool else {
                throw ScriptError(code: .usage, message: "The \(key) parameter must be true or false.")
            }
            return flag
        }

        func integer(_ key: String) throws -> Int? {
            guard let value = values[key] else { return nil }
            guard let number = value as? Int else {
                throw ScriptError(code: .usage, message: "The \(key) parameter must be a whole number.")
            }
            return number
        }

        /// One address as text, or a list of addresses.
        func addresses(_ key: String) throws -> [String] {
            guard let value = values[key] else { return [] }
            if let one = value as? String { return [one] }
            if let many = value as? [Any], let texts = many as? [String] { return texts }
            throw ScriptError(code: .usage, message: "The \(key) parameter must be an address or a list of addresses.")
        }

        func compose() throws -> Compose {
            Compose(to: try addresses("to"), cc: try addresses("cc"), bcc: try addresses("bcc"),
                    subject: try text("subject") ?? "", body: try text("body") ?? "", account: try text("account"))
        }
    }
}
