import Foundation

public enum ScriptLevel: Int, Codable, Sendable, Comparable {
    case open = 1, readOrganize = 2, send = 3

    public static func < (a: ScriptLevel, b: ScriptLevel) -> Bool { a.rawValue < b.rawValue }
}

/// A message or thread named by its Gmail id. `account` is the address the caller typed, or nil.
public struct MessageID: Codable, Hashable, Sendable {
    public var account: String?
    public var id: String
    public init(account: String?, id: String) { self.account = account; self.id = id }
}

public struct Compose: Codable, Equatable, Sendable {
    public var to: [String]
    public var cc: [String]
    public var bcc: [String]
    public var subject: String
    public var body: String
    public var account: String?

    public init(to: [String] = [], cc: [String] = [], bcc: [String] = [], subject: String = "",
                body: String = "", account: String? = nil) {
        self.to = to; self.cc = cc; self.bcc = bcc; self.subject = subject; self.body = body
        self.account = account
    }
}

public enum OpenTarget: Codable, Equatable, Sendable {
    case inbox(account: String?)
    case label(name: String, account: String?)
    case search(String)
    case message(MessageID)
}

public enum ScriptRequest: Codable, Equatable, Sendable {
    case open(OpenTarget)
    case draft(Compose)
    case reply(MessageID, all: Bool, body: String?, send: Bool)
    case check(account: String?)
    case accounts
    case labels(account: String?)
    case list(mailbox: String?, unreadOnly: Bool, limit: Int, account: String?)
    case search(query: String, limit: Int, account: String?)
    case read(MessageID)
    case thread(MessageID)
    case attachments(MessageID, saveTo: String?)
    case label(MessageID, label: String)
    case unlabel(MessageID, label: String)
    case markRead(MessageID)
    case markUnread(MessageID)
    case star(MessageID)
    case unstar(MessageID)
    case archive(MessageID)
    case moveToInbox(MessageID)
    case saveDraft(Compose)
    case send(Compose)
    case sendDraft(MessageID)
    case version

    /// The permission level that must be granted before this request runs.
    public var level: ScriptLevel {
        switch self {
        case .open, .draft, .check, .version: .open
        case .reply(_, _, _, let send): send ? .send : .open
        case .send, .sendDraft: .send
        default: .readOrganize
        }
    }

    /// The CLI spelling, for logs. Never includes arguments.
    public var name: String {
        switch self {
        case .open: "open"
        case .draft: "draft"
        case .reply: "reply"
        case .check: "check"
        case .accounts: "accounts"
        case .labels: "labels"
        case .list: "list"
        case .search: "search"
        case .read: "read"
        case .thread: "thread"
        case .attachments: "attachments"
        case .label: "label"
        case .unlabel: "unlabel"
        case .markRead: "mark-read"
        case .markUnread: "mark-unread"
        case .star: "star"
        case .unstar: "unstar"
        case .archive: "archive"
        case .moveToInbox: "move-to-inbox"
        case .saveDraft: "save-draft"
        case .send: "send"
        case .sendDraft: "send-draft"
        case .version: "version"
        }
    }
}

/// JSON (sorted keys, so output is deterministic) for the Apple event that carries a request or a result.
public enum ScriptWire {
    private struct Envelope: Codable {
        var ok: ScriptResult?
        var error: ScriptError?
    }

    private static func encoder() -> JSONEncoder {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys]
        return e
    }

    private static func string(_ data: Data) throws -> String {
        guard let s = String(data: data, encoding: .utf8) else {
            throw ScriptError(code: .failed, message: "Could not encode the message.")
        }
        return s
    }

    public static func encode(_ request: ScriptRequest) throws -> String {
        try string(encoder().encode(request))
    }

    public static func decodeRequest(_ json: String) throws -> ScriptRequest {
        try JSONDecoder().decode(ScriptRequest.self, from: Data(json.utf8))
    }

    public static func encode(_ response: Result<ScriptResult, ScriptError>) throws -> String {
        let env: Envelope
        switch response {
        case .success(let r): env = Envelope(ok: r, error: nil)
        case .failure(let e): env = Envelope(ok: nil, error: e)
        }
        return try string(encoder().encode(env))
    }

    public static func decodeResponse(_ json: String) throws -> Result<ScriptResult, ScriptError> {
        let env = try JSONDecoder().decode(Envelope.self, from: Data(json.utf8))
        if let e = env.error { return .failure(e) }
        if let r = env.ok { return .success(r) }
        throw ScriptError(code: .failed, message: "The reply held neither a result nor an error.")
    }
}
