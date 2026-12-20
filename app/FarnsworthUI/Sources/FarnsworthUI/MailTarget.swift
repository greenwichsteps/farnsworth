/// What the user picked or is acting on: a whole conversation, or one message (GRE-448 §5.3), scoped to
/// the account it belongs to (GRE-205 bare-id scoping).
///
/// It replaces the bare thread id wherever something is selected or acted on. A bare id cannot say which
/// of the two it means: in the founder's store 280 of 290 threads share their id with one of their own
/// messages, so a string-keyed selection or action would be ambiguous for almost every thread. The
/// account is carried for the same reason at the next level up: a Gmail id is scoped to the mailbox that
/// issued it, so two accounts can have their own thread or message sharing one id, and a target that
/// forgot which account it came from could select or mutate the wrong account's mail.
public enum MailTarget: Hashable, Sendable {
    case thread(account: String, id: String)
    case message(account: String, id: String)

    /// Whether a list in `mode` lists targets of this kind: conversations list threads, messages list
    /// messages. What lets a selection prune leave a mode switch's not-yet-mapped target alone
    /// (review 2026-09-28, L1).
    func isShown(in mode: ListMode) -> Bool {
        switch (self, mode) {
        case (.thread, .conversations), (.message, .messages): return true
        default: return false
        }
    }

    /// Which account this target belongs to.
    public var accountId: String {
        switch self {
        case .thread(let account, _), .message(let account, _): return account
        }
    }

    /// The Gmail id, meaningful only within `accountId`.
    public var id: String {
        switch self {
        case .thread(_, let id), .message(_, let id): return id
        }
    }

    /// The drag-and-drop payload, `"thread:<account>:<id>"` or `"message:<account>:<id>"`. A drop has to
    /// carry the kind and the account as well as the id, for the same reasons the type does.
    ///
    /// Split on the FIRST colon after the kind, not the last: an account id is `primary` or a UUID and a
    /// Gmail id is hex, so neither one contains a colon, and either split point would agree. The first is
    /// chosen because it is the one that generalizes if that ever stops being true.
    public var transferString: String {
        switch self {
        case .thread(let account, let id): return "thread:\(account):\(id)"
        case .message(let account, let id): return "message:\(account):\(id)"
        }
    }

    /// Decodes `transferString`. Anything else -- including an empty account or id, or the two-part
    /// payload this used to be before the account was added -- is nil, and the drop does nothing.
    public init?(transferString: String) {
        let parts = transferString.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count == 3, !parts[1].isEmpty, !parts[2].isEmpty else { return nil }
        let account = String(parts[1])
        let id = String(parts[2])
        switch parts[0] {
        case "thread": self = .thread(account: account, id: id)
        case "message": self = .message(account: account, id: id)
        default: return nil
        }
    }
}
