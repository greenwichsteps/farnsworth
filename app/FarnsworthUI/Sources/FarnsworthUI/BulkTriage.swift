/// What a triage action means when it is pointed at SEVERAL rows at once (GRE-194).
///
/// **A bulk toggle is not a toggle, and that is the whole idea here.** Every single-row toggle in this
/// app decides its direction inside the store's own write transaction, because deciding it from
/// `list.rows` first is the read-then-write split that GRE-267 was created to remove and GRE-414 had to
/// re-fix. Doing that per row in a batch would be worse than stale: it would be INCOHERENT. Press "Mark
/// as Read" over three read rows and one unread one, and per-row toggling marks three unread and one
/// read, which is not what any of the four words on the button said.
///
/// So a bulk action is ABSOLUTE. The direction is chosen ONCE, from the selection, and every row is
/// written to that state. The stale-read hazard that forced the store-side decision does not exist for
/// an absolute write, because it is idempotent: if the rows moved under us the worst case is writing a
/// label a message already carries, which changes nothing and reports nothing.
///
/// The direction rules below are Gmail's and Apple Mail's: the action is the one that has something to
/// do. If anything is unread, the button reads them; only when every row is already read does it offer
/// to make them unread.
public enum BulkTriage {
    /// True when "read/unread" over this selection should mark them READ.
    public static func marksRead(_ rows: [MailRow]) -> Bool {
        rows.contains(where: \.isUnread)
    }

    /// True when "star/unstar" over this selection should STAR them.
    public static func stars(_ rows: [MailRow]) -> Bool {
        rows.contains(where: { !$0.isStarred })
    }

    /// True when "important/not important" over this selection should MARK them important (GRE-524).
    public static func marksImportant(_ rows: [MailRow]) -> Bool {
        rows.contains(where: { !$0.isImportant })
    }

    /// True when "trash/put back" over this selection should TRASH them.
    public static func trashes(_ rows: [MailRow]) -> Bool {
        rows.contains(where: { !$0.isInTrash })
    }

    /// True when "spam/not spam" over this selection should REPORT them.
    public static func reportsSpam(_ rows: [MailRow]) -> Bool {
        rows.contains(where: { !$0.isInSpam })
    }

    /// The transient status line: "Archived", or "Archived 4 conversations".
    ///
    /// A single row keeps the wording it already had, because that line has been live since
    /// 2026-09-09 and a bulk feature is no reason to reword the common case.
    public static func status(_ verb: String, count: Int, mode: ListMode) -> String {
        guard count > 1 else { return verb }
        return "\(verb) \(count) \(unit(mode))"
    }

    /// "Marked unread", or "Marked 4 messages unread": the count after the verb, before the rest
    /// (founder, 2026-11-04: "Marked unread 4 messages" read wrong).
    public static func status(_ verb: String, _ rest: String, count: Int, mode: ListMode) -> String {
        guard count > 1 else { return "\(verb) \(rest)" }
        return "\(verb) \(count) \(unit(mode)) \(rest)"
    }

    /// What the reading pane says instead of a conversation, when several rows are selected: there is
    /// no one message to show, and the pane must say so rather than keep the last one up behind a
    /// toolbar that now acts on four.
    public static func selectionSummary(count: Int, mode: ListMode) -> String {
        "\(count) \(unit(mode)) selected"
    }

    /// The unit follows the list's mode, for the same reason the mailbox title's does: with threading
    /// off the rows ARE messages, and calling four of them conversations is simply false (GRE-448).
    private static func unit(_ mode: ListMode) -> String {
        mode == .conversations ? "conversations" : "messages"
    }
}
