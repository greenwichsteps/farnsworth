import Foundation

/// One row of an unthreaded list (GRE-448 §6.1): a single message, never a union over its thread.
///
/// Every flag the list shows (unread, starred, Inbox, Spam) is read from `labelIds`, which holds THIS
/// message's labels only. That is the reason the type exists: `ThreadSummary.labelIds` is the union over
/// the thread, so a message row built from it would light a sibling's star on every message.
public struct MessageSummary: Identifiable, Equatable, Sendable {
    /// Which account this message belongs to (GRE-205). A bare `id` can exist in two accounts (Gmail
    /// ids are per mailbox and time-derived), so this plus `id` is what makes a row unambiguous; see
    /// `MessageRef`.
    public let accountId: String
    /// The message id.
    public let id: String
    public let threadId: String
    public let subject: String?
    public let sender: String?
    public let snippet: String?
    /// `internalDate`.
    public let date: Date?
    /// This message's labels only.
    public let labelIds: Set<String>
    public let hasAttachments: Bool

    public init(accountId: String, id: String, threadId: String, subject: String?, sender: String?, snippet: String?,
                date: Date?, labelIds: Set<String>, hasAttachments: Bool) {
        self.accountId = accountId
        self.id = id; self.threadId = threadId; self.subject = subject; self.sender = sender
        self.snippet = snippet; self.date = date; self.labelIds = labelIds; self.hasAttachments = hasAttachments
    }
}
