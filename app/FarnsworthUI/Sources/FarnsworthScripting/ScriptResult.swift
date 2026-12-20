import Foundation

public struct AccountInfo: Codable, Equatable, Sendable {
    public var address: String
    public var name: String?
    public init(address: String, name: String?) { self.address = address; self.name = name }
}

public struct LabelInfo: Codable, Equatable, Sendable {
    public var account: String
    public var id: String
    public var name: String
    public var type: String
    public init(account: String, id: String, name: String, type: String) {
        self.account = account; self.id = id; self.name = name; self.type = type
    }
}

public struct MessageInfo: Codable, Equatable, Sendable {
    public var account: String
    public var id: String
    public var thread: String
    public var from: String?
    public var to: [String]
    public var cc: [String]
    public var subject: String?
    /// ISO 8601.
    public var date: String?
    public var snippet: String?
    public var labels: [String]
    public var unread: Bool
    public var starred: Bool
    public var hasAttachments: Bool

    public init(account: String, id: String, thread: String, from: String?, to: [String], cc: [String],
                subject: String?, date: String?, snippet: String?, labels: [String], unread: Bool,
                starred: Bool, hasAttachments: Bool) {
        self.account = account; self.id = id; self.thread = thread; self.from = from; self.to = to
        self.cc = cc; self.subject = subject; self.date = date; self.snippet = snippet
        self.labels = labels; self.unread = unread; self.starred = starred
        self.hasAttachments = hasAttachments
    }
}

public struct MessageDetail: Codable, Equatable, Sendable {
    public var info: MessageInfo
    public var body: String
    public init(info: MessageInfo, body: String) { self.info = info; self.body = body }
}

public struct AttachmentInfo: Codable, Equatable, Sendable {
    public var id: String
    public var filename: String?
    public var mimeType: String?
    public var size: Int?
    public var savedTo: String?
    public init(id: String, filename: String?, mimeType: String?, size: Int?, savedTo: String?) {
        self.id = id; self.filename = filename; self.mimeType = mimeType; self.size = size
        self.savedTo = savedTo
    }
}

public enum ScriptResult: Codable, Equatable, Sendable {
    case ok(String?)
    case accounts([AccountInfo])
    case labels([LabelInfo])
    case messages([MessageInfo])
    case message(MessageDetail)
    case thread([MessageDetail])
    case attachments([AttachmentInfo])
    case queued(id: String, sendsAt: String?)
}
