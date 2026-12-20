import Foundation
import GRDB

public struct Message: Codable, FetchableRecord, PersistableRecord, Equatable, Sendable {
    public static let databaseTableName = "message"
    public var id: String
    public var threadId: String
    public var sender: String?
    public var toRecipients: String?
    public var cc: String?
    public var bcc: String?
    public var subject: String?
    public var snippet: String?
    public var internalDate: Date?
    public var sizeEstimate: Int?
    public var hasAttachments: Bool
    /// The message's own Message-ID, References and Reply-To headers, kept so a reply needs no Gmail
    /// call (app/reply-headers-design.md). NULL `messageIdHeader` means never captured; once captured,
    /// a header the message does not have is `""`. The three are written together.
    public var messageIdHeader: String?
    public var referencesHeader: String?
    public var replyToHeader: String?
    /// The sender's List-Unsubscribe (RFC 2369) and List-Unsubscribe-Post (RFC 8058) headers, kept so
    /// the reading pane can offer Unsubscribe (GRE-574, app/gre-574-unsubscribe-design.md). Same shape
    /// as the reply headers: NULL `listUnsubscribeHeader` means never captured, `""` captured and
    /// absent. The two are written together.
    public var listUnsubscribeHeader: String?
    public var listUnsubscribePostHeader: String?
    /// Whether Gmail's own `Authentication-Results` confirmed the From address's domain (security review
    /// L2, `GmailSync.SenderAuthentication`): "Always load images" trusts a sender only when it did.
    /// NULL means never captured (mail synced before this was kept), filled when the message is opened.
    public var senderAuthenticated: Bool?
    /// Which account's mail this is (GRE-205). Defaulted so every existing caller and fixture is
    /// unchanged; a second account is the thing that has to say which one it means.
    public var accountId: String

    public init(id: String, threadId: String, sender: String? = nil, toRecipients: String? = nil,
                cc: String? = nil, bcc: String? = nil, subject: String? = nil, snippet: String? = nil,
                internalDate: Date? = nil, sizeEstimate: Int? = nil, hasAttachments: Bool = false,
                messageIdHeader: String? = nil, referencesHeader: String? = nil, replyToHeader: String? = nil,
                listUnsubscribeHeader: String? = nil, listUnsubscribePostHeader: String? = nil,
                senderAuthenticated: Bool? = nil, accountId: String = Account.migratedID) {
        self.accountId = accountId
        self.id = id; self.threadId = threadId; self.sender = sender; self.toRecipients = toRecipients
        self.cc = cc; self.bcc = bcc; self.subject = subject; self.snippet = snippet
        self.internalDate = internalDate; self.sizeEstimate = sizeEstimate; self.hasAttachments = hasAttachments
        self.messageIdHeader = messageIdHeader; self.referencesHeader = referencesHeader
        self.replyToHeader = replyToHeader
        self.listUnsubscribeHeader = listUnsubscribeHeader; self.listUnsubscribePostHeader = listUnsubscribePostHeader
        self.senderAuthenticated = senderAuthenticated
    }
}
