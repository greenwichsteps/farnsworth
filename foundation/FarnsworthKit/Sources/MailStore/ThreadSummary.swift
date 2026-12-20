import Foundation

public struct ThreadSummary: Sendable, Equatable {
    /// Which account this thread belongs to (GRE-205). A bare `id` can exist in two accounts (Gmail
    /// ids are per mailbox and time-derived), so this plus `id` is what makes a row unambiguous; see
    /// `MessageRef`.
    public let accountId: String
    public let id: String
    public let subject: String?
    public let latestDate: Date?
    public let snippet: String?
    public let participants: [String]
    public let unreadCount: Int
    /// How many of the thread's messages are unsent drafts (GRE-475). A count, not a flag, because the
    /// message list renders one Draft marker per draft the way Gmail does; `labelIds` carries DRAFT
    /// when there is at least one and can never say how many.
    public let draftCount: Int
    public let messageCount: Int
    public let labelIds: [String]
    /// True if any message in the thread has an attachment (drives the list paperclip indicator).
    public let hasAttachments: Bool

    public init(accountId: String, id: String, subject: String?, latestDate: Date?, snippet: String?,
                participants: [String], unreadCount: Int, draftCount: Int, messageCount: Int,
                labelIds: [String], hasAttachments: Bool = false) {
        self.accountId = accountId
        self.id = id; self.subject = subject; self.latestDate = latestDate; self.snippet = snippet
        self.participants = participants; self.unreadCount = unreadCount
        self.draftCount = draftCount
        self.messageCount = messageCount; self.labelIds = labelIds; self.hasAttachments = hasAttachments
    }
}
