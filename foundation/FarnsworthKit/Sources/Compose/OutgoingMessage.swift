import Foundation

public struct OutgoingAttachment: Sendable, Equatable {
    public let filename: String
    public let mimeType: String
    public let data: Data
    /// Set for a photo shown INSIDE the text (GRE-546): the HTML names it as `cid:<contentID>`, and it
    /// is sent inline beside the body in `multipart/related`. Nil for an ordinary attachment.
    public let contentID: String?
    public init(filename: String, mimeType: String, data: Data, contentID: String? = nil) {
        self.filename = filename; self.mimeType = mimeType; self.data = data; self.contentID = contentID
    }
}

public struct OutgoingMessage: Sendable, Equatable {
    /// The From address, when the sender is not the account's default (GRE-199 alias picker).
    ///
    /// Nil means "let Gmail fill it in", which is what every send did before aliases existed and what
    /// the primary address still does. Gmail REJECTS a From that is not a verified `sendAs` on the
    /// account, so this is not a free-text header: it is only ever set from `sendAs.list`.
    public var from: String?
    public var to: [String]
    public var cc: [String]
    public var bcc: [String]
    public var subject: String
    public var text: String?
    public var html: String?
    public var attachments: [OutgoingAttachment]
    public var inReplyTo: String?       // parent Message-ID header value, e.g. "<abc@mail.gmail.com>"
    public var references: [String]     // Message-ID header values, oldest first

    public init(to: [String], cc: [String] = [], bcc: [String] = [], subject: String,
                text: String? = nil, html: String? = nil, attachments: [OutgoingAttachment] = [],
                inReplyTo: String? = nil, references: [String] = [], from: String? = nil) {
        self.from = from
        self.to = to; self.cc = cc; self.bcc = bcc; self.subject = subject
        self.text = text; self.html = html; self.attachments = attachments
        self.inReplyTo = inReplyTo; self.references = references
    }
}
