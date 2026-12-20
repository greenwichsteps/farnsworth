import Foundation

/// A local change Gmail refused for good, which the store has already undone (GRE-415).
///
/// The plain-value half of the `MutationFlushing` seam. `FarnsworthUI` links only the MailStore
/// product, so neither `GmailSync`'s own report nor the `GmailError` behind it can cross; the app
/// target maps one onto the other, the way `OutboxUIEntry` and `ReplyContext` already do.
///
/// Gmail's explanation is deliberately NOT carried across. The only surface for this is the sidebar's
/// status line: one line, tail-truncated, in a column around 200pt wide. A sentence cut off mid-word
/// would tell the user less than the short one it displaced. The CLI prints the reason instead, and
/// if a surface with room for it ever exists this is where it would arrive.
public struct RevertedChange: Sendable, Equatable {
    /// Which of the queue's three operations was refused. The labels alone cannot say: a rejected
    /// trash carries `add TRASH, remove INBOX`, which is what the queue entry holds and not what the
    /// user pressed.
    public enum Kind: Sendable, Equatable { case labels, trash, untrash }

    public let kind: Kind
    /// What the change added and removed, which is exactly what the revert put back.
    public let added: [String]
    public let removed: [String]
    /// The account whose queue the change came from, so a label id in `added`/`removed` can be named
    /// as THAT account's label: `Label_3` is a different label in each account. Nil when the caller
    /// does not know it (tests of the pure wording, and any single-account path).
    public let accountId: String?

    public init(kind: Kind, added: [String], removed: [String], accountId: String? = nil) {
        self.kind = kind
        self.added = added
        self.removed = removed
        self.accountId = accountId
    }
}

/// The one status line for a batch of reverted changes.
///
/// A BATCH, because one user action queues one mutation per MESSAGE: a rejected trash on a
/// five-message conversation comes back as five identical reports, and five lines would say less than
/// one. Identical verbs collapse into one sentence; a genuinely mixed batch says so rather than
/// naming whichever happened to be first.
enum RevertedChangeStatus {
    /// Nil for an empty batch, which is the overwhelmingly common case: `applyStoreChange` asks after
    /// every flush and nothing must replace the success line unless something was actually undone.
    static func message(for changes: [RevertedChange], labelName: (String) -> String) -> String? {
        message(for: changes, labelName: { id, _ in labelName(id) })
    }

    /// The same, naming each label as its OWN account's label (`labelName(id, accountId)`).
    static func message(for changes: [RevertedChange], labelName: (String, String?) -> String) -> String? {
        let verbs = Set(changes.map { verb($0, labelName: labelName) })
        guard let only = verbs.first else { return nil }
        guard verbs.count == 1 else { return "Couldn't save some changes. Undone." }
        return "Couldn't \(only). Undone."
    }

    /// What the user asked for, in the words the action surfaces use for it.
    ///
    /// Derived from the MUTATION, never from the action that queued it, and that is not a
    /// convenience. A flush drains whatever the queue holds, which can include an entry from an
    /// earlier action or from a previous launch, so naming "the thing you just pressed" would
    /// confidently name the wrong thing. The same discipline as `SpamAction`, one level further out:
    /// a caption must come from the thing it describes.
    ///
    /// The fallback is deliberately vague rather than a list of label ids. Every shape the app itself
    /// queues is named above it; anything reaching the fallback is a combination no surface produces,
    /// and "add Label_9, remove CATEGORY_FORUMS" would be worse than saying less.
    static func verb(_ c: RevertedChange, labelName: (String, String?) -> String) -> String {
        withoutActuallyEscaping(labelName) { named in verb(c, named: { named($0, c.accountId) }) }
    }

    private static func verb(_ c: RevertedChange, named labelName: (String) -> String) -> String {
        switch c.kind {
        case .trash: return "move to Trash"
        case .untrash: return "move back"
        case .labels: break
        }
        let added = Set(c.added), removed = Set(c.removed)
        // Order matters: "Report Spam" is `add SPAM, remove INBOX` and "Not Spam" is
        // `add INBOX, remove SPAM`, so both name a label the plainer rules below would match first.
        if added.contains("SPAM") { return "report spam" }
        if added.contains("INBOX") || removed.contains("SPAM") { return "move to Inbox" }
        // Archive is the one that removes INBOX and adds nothing. "Move to" removes it as well, and
        // is caught by the destination rules below.
        if added.isEmpty && removed.contains("INBOX") { return "archive" }
        if added == ["STARRED"] { return "star" }
        if removed == ["STARRED"] { return "unstar" }
        if added == ["UNREAD"] { return "mark unread" }
        if removed == ["UNREAD"] { return "mark read" }
        // One destination and nothing taken away is the additive `applyLabel` (a drag onto a label);
        // with something taken away it is `moveTo` or `recategorize`, which is a move.
        if let destination = c.added.count == 1 ? c.added[0] : nil {
            return removed.isEmpty ? "label \(labelName(destination))" : "move to \(labelName(destination))"
        }
        if added.isEmpty, let gone = c.removed.count == 1 ? c.removed[0] : nil {
            return "remove \(labelName(gone))"
        }
        return "save that change"
    }
}
