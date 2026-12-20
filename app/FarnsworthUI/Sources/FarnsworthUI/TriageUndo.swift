import MailStore

/// One reversible triage action (GRE-414).
///
/// Captured at the moment the action is applied, because the information needed to reverse it exists
/// only there: what each message's label set actually lost and gained, or which direction the trash
/// went. Reading it back from the store afterwards cannot work, since by then the change has happened.
///
/// It carries the INVERSE, already computed. The alternative is storing what was done and inverting at
/// undo time, which puts the same decision in two places and is how a caption and its action drifted
/// apart twice in the per-message menu (GRE-476 review).
struct TriageUndo: Equatable {
    let action: Action
    /// The verb, so the Edit menu reads "Undo Archive" the way macOS expects.
    let name: String

    /// An inverse is narrowed TWICE: to the messages the action changed, and to the labels each of
    /// those messages actually carried.
    ///
    /// Narrowing only to the messages is not enough, and the first cut of this type did exactly that.
    /// A thread-level write is not uniform across its messages (archiving removes INBOX from all of
    /// them, but a trashed draft never had INBOX), and neither is a single message's write uniform
    /// across the labels it names. "Move to Inbox" is `add INBOX, remove [SPAM, TRASH]`; reversing it
    /// by swapping those lists writes SPAM and TRASH onto ordinary archived mail that carried neither,
    /// and the SPAM half is live-verified to stick in Gmail. `MessageLabelDelta` is the store's report
    /// of what each write really did, and this is that report, inverted.
    struct MessageUndo: Equatable {
        /// Which account this message belongs to (GRE-205 bare-id scoping), so replaying the inverse
        /// writes to the account the forward action actually touched rather than to whichever account
        /// a colliding id happens to resolve to first.
        let accountId: String
        let messageID: String
        let add: [String]
        let remove: [String]

        /// The write that puts one message back the way it was.
        init(reversing delta: MessageLabelDelta) {
            accountId = delta.accountId
            messageID = delta.messageID
            add = delta.removed
            remove = delta.added
        }
        init(accountId: String, messageID: String, add: [String], remove: [String]) {
            self.accountId = accountId
            self.messageID = messageID
            self.add = add
            self.remove = remove
        }
    }

    enum Action: Equatable {
        /// Per message, and already inverted.
        case labels([MessageUndo])
        /// Gmail's trash and untrash are their own endpoints rather than label writes, so they cannot
        /// be expressed as a delta (GRE-191).
        ///
        /// `trash` re-trashes, which restores the whole prior state on its own: trashing removes INBOX
        /// again, whatever the put-back added. `untrash` carries per message what the trash took away,
        /// because the store's own Put Back files a message in the Inbox and an archived conversation
        /// has never been there. Each entry names its own account (GRE-205), because a bulk put-back
        /// can span accounts in the unified view.
        case trash([MessageRef])
        case untrash([MessageUndo])

        var isEmpty: Bool {
            switch self {
            case .labels(let entries): entries.isEmpty
            case .trash(let ids): ids.isEmpty
            case .untrash(let entries): entries.isEmpty
            }
        }
    }

    /// Nil when the action changed nothing, which is what makes a no-op leave the previous undo alone
    /// rather than replacing it with one that would do nothing.
    init?(action: Action, name: String) {
        guard !action.isEmpty else { return nil }
        self.action = action
        self.name = name
    }

    /// The common case: reverse what a label write reported.
    init?(reversing deltas: [MessageLabelDelta], name: String) {
        self.init(action: .labels(deltas.map(MessageUndo.init(reversing:))), name: name)
    }
}
