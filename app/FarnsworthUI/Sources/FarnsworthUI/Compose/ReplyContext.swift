/// Editable reply context resolved from the parent message's headers (GRE-288b). Mirrors the
/// foundation `Composer.ReplyContext` field-for-field; `LiveCompose` maps between them so
/// `FarnsworthUI` never needs to import GmailSync (see `MailComposing`).
public struct ReplyContext: Sendable, Equatable {
    public let to: String, cc: String, subject: String
    public let inReplyTo: String?
    public let references: [String]
    public let threadId: String?
    public init(to: String, cc: String, subject: String, inReplyTo: String?, references: [String], threadId: String?) {
        self.to = to; self.cc = cc; self.subject = subject
        self.inReplyTo = inReplyTo; self.references = references; self.threadId = threadId
    }
}

/// A message's own threading headers (GRE-512 Task 6), read back from a reopened draft so that every
/// later write of it, which REPLACES Gmail's copy, keeps it a reply. Mirrors the foundation's
/// `Composer.threadingHeaders`, for the same reason `ReplyContext` mirrors its type: FarnsworthUI
/// cannot import GmailSync.
public struct ThreadingHeaders: Sendable, Equatable {
    public let inReplyTo: String?
    public let references: [String]
    public init(inReplyTo: String?, references: [String]) {
        self.inReplyTo = inReplyTo; self.references = references
    }
    public static let none = ThreadingHeaders(inReplyTo: nil, references: [])
}
