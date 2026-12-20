import Foundation

/// A membership chip shown on a thread row (GRE-391): the thread's Inbox membership or a user label,
/// so e.g. in All Mail you can see a thread is also in the Inbox / carries a label.
public struct RowChip: Equatable, Sendable {
    public let name: String
    public let isSystem: Bool   // true = a mailbox (Inbox) -> neutral chip; false = a user label
    /// The label's own Gmail colour, when it has one (GRE-407). Nil for mailboxes, which carry none,
    /// and for a user label the account never coloured; both fall back to the neutral treatment.
    ///
    /// The raw hex, NOT a resolved colour: what it resolves to depends on the theme and on whether the
    /// row is selected, and neither is known here.
    public let colorHex: String?

    public init(name: String, isSystem: Bool, colorHex: String? = nil) {
        self.name = name
        self.isSystem = isSystem
        self.colorHex = colorHex
    }
}

/// A user label as the row chips need it: its name, and its colour if Gmail has one (GRE-391, GRE-407).
struct ChipLabel: Hashable, Sendable {
    let name: String
    let colorHex: String?
}

/// One row of the message list: a whole conversation, or a single message with threading off (GRE-448).
public struct MailRow: Identifiable, Equatable, Sendable {
    /// What selecting, dragging or acting on the row targets. Typed, because a thread and one of its
    /// messages usually share an id, so a bare string could not say which one the user meant.
    public let id: MailTarget
    /// Which account this row's mail belongs to (GRE-205 bare-id scoping). Read off `id` rather than
    /// stored a second time: `id` already carries the account, and a row whose own `accountId` could
    /// disagree with its target's is exactly the two-facts-one-question shape this codebase has been
    /// bitten by before.
    public var accountId: String { id.accountId }
    /// The conversation the row belongs to: the thread's own id on a thread row, the message's thread on
    /// a message row. Drafts reopen by it, and switching modes maps the selection through it.
    public let threadID: String
    /// Everyone who has written in the conversation, oldest first, deduplicated (GRE-475). One entry on
    /// a message row. Addresses are carried, not just names, because the row shows the user's own
    /// address as "me" and only a comparison against `selfAddress` can find it.
    public let participants: [Person]
    /// How many of the conversation's messages are unsent drafts, which is how many Draft markers the
    /// row draws. 1 or 0 on a message row.
    public let draftCount: Int
    public let subject: String     // "(no subject)" when nil/empty
    public let snippet: String
    public let date: String        // preformatted, e.g. "10:42" / "Tue" / "Aug 3"
    public let isUnread: Bool
    public let isStarred: Bool
    public let isInInbox: Bool     // drives Archive vs Move-to-Inbox in the toolbar (GRE-374 follow-up)
    public let isInSpam: Bool      // drives Report-Spam vs Not-Spam for the ⇧⌘J action
    public let isInTrash: Bool     // drives Move to Trash vs Put Back (GRE-481)
    public let isImportant: Bool   // drives Mark as Important vs Not Important (GRE-524)
    public let chips: [RowChip]    // GRE-391: membership chips, excluding the current mailbox
    public let messageCount: Int   // 1 on a message row, which is what keeps its count capsule hidden
    public let hasAttachments: Bool   // the message, or any message of the thread, has an attachment (paperclip)
    /// A sign-in code in this row's subject or snippet, offered until `loginCodeExpires` (GRE-571).
    public let loginCode: String?
    public let loginCodeExpires: Date?

    public init(id: MailTarget, threadID: String, participants: [Person], draftCount: Int = 0,
                subject: String, snippet: String, date: String,
                isUnread: Bool, isStarred: Bool, isInInbox: Bool, chips: [RowChip], messageCount: Int,
                hasAttachments: Bool = false, isInSpam: Bool = false, isInTrash: Bool = false,
                isImportant: Bool = false, loginCode: String? = nil, loginCodeExpires: Date? = nil) {
        self.id = id; self.threadID = threadID
        self.participants = participants; self.draftCount = draftCount
        self.subject = subject; self.snippet = snippet; self.date = date
        self.isUnread = isUnread; self.isStarred = isStarred; self.isInInbox = isInInbox
        self.isInSpam = isInSpam
        self.isInTrash = isInTrash
        self.isImportant = isImportant
        self.chips = chips; self.messageCount = messageCount; self.hasAttachments = hasAttachments
        self.loginCode = loginCode; self.loginCodeExpires = loginCodeExpires
    }
}
