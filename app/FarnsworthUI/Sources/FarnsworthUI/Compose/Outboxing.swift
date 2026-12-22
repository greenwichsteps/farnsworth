import Foundation

/// What Undo or Cancel did.
public enum OutboxTakeBack: Equatable, Sendable {
    case done
    /// The send already went, or is going.
    case tooLate
    /// Not taken back and not sent: the row is still queued.
    case refused(anotherCopy: Bool)
}

public extension Outboxing {
    func undoOutcome(id: String) async -> OutboxTakeBack { await undo(id: id) ? .done : .tooLate }
    func cancelOutcome(id: String) async -> OutboxTakeBack { await cancel(id: id); return .done }
}

public struct OutboxUIEntry: Identifiable, Sendable, Equatable {
    public let id: String, to: String, subject: String, status: String
    public let error: String?
    /// The row failed the queue's check (`MailStore.QueueSigner`): it is not sent until the user
    /// chooses Send ("Needs your OK"), and Discard removes it (fix round 2026-12-20: fail visible).
    public let needsYourOK: Bool
    public init(id: String, to: String, subject: String, status: String, error: String?, needsYourOK: Bool = false) {
        self.id = id; self.to = to; self.subject = subject; self.status = status; self.error = error
        self.needsYourOK = needsYourOK
    }
}

public protocol Outboxing: Sendable {
    /// Returns the outbox entry's id, which is the handle Undo Send needs. `sendAfter` holds the
    /// message back until then; nil sends at the next flush. `from` is the alias to send as, already
    /// canonical, and nil means the account's own default (GRE-199). `accountId` is the account whose
    /// Gmail the message leaves from (GRE-512); there is no default, because a message sent from the
    /// wrong mailbox cannot be taken back.
    func enqueue(to: String, cc: String, bcc: String, subject: String, text: String?, html: String?,
                 attachments: [ComposeAttachment], inReplyTo: String?, references: [String],
                 threadId: String?, sendAfter: Date?, from: String?, accountId: String) async throws -> String
    /// `accountId` is the account the draft `draftId` lives in, which is also the one it sends from.
    func enqueueExistingDraft(draftId: String, threadId: String?, toSummary: String, subject: String,
                              sendAfter: Date?, accountId: String) async throws -> String
    /// Returns the accounts whose queue could not be drained (GRE-205), rather than throwing: one
    /// account's dead credentials must not stop every other account's mail from going out.
    func flush() async -> [AccountSyncFailure]
    /// Send everything queued now, Undo Send holds included: for when waiting out a hold would leave the
    /// message unsent for hours (the app closing, the Mac going to sleep). Same failures as `flush`.
    func flushIgnoringHolds() async -> [AccountSyncFailure]
    func retry(id: String) async
    func cancel(id: String) async
    /// Open Draft, on a row that waits for the user's OK: reads the draft the row names from Gmail
    /// into the store, so compose can open it as Gmail has it. Sends nothing. There is no Send on
    /// such a row: the row's recipient and subject are writable by other programs, so the user
    /// checks the real draft in compose and sends from there (security review of the fix round, 1).
    func prepareDraft(id: String) async -> OutboxDraftOpening
    /// Discard, on a row that waits for the user's OK: only the row goes; the Gmail draft stays in
    /// Drafts. False when the row could not be removed safely (it stays, and must not be treated as
    /// gone: Open Draft would otherwise send the draft a second time).
    func discard(id: String) async -> Bool
    /// Take a queued message back during its hold. False means the send already went, which the
    /// caller must report rather than swallow. Unlike `cancel`, the Gmail draft is kept.
    func undo(id: String) async -> Bool
    /// Undo with the reason it did not happen. `refused` means the row is still queued and was not
    /// sent by this copy, so "too late" would be false (final review of signed-queue-3, I2).
    func undoOutcome(id: String) async -> OutboxTakeBack
    /// Cancel, the same way.
    func cancelOutcome(id: String) async -> OutboxTakeBack
    /// `accounts` has no default (GRE-205 fix wave I1): this used to read every account unconditionally,
    /// which disagreed with `MailStore.outboxCount(accounts:)` -- the scoped count the sidebar reads to
    /// decide whether the Outbox row (and so this pane) shows at all. Scoped to B, a failed send in A
    /// left the badge at zero, so the row never drew and that entry's Retry/Cancel were unreachable from
    /// ANY scope. A default here would silently reintroduce that disagreement.
    func entries(accounts: Set<String>) async -> [OutboxUIEntry]
}

public struct NoOutbox: Outboxing {
    public init() {}
    public func enqueue(to: String, cc: String, bcc: String, subject: String, text: String?, html: String?,
                        attachments: [ComposeAttachment], inReplyTo: String?, references: [String],
                        threadId: String?, sendAfter: Date?, from: String?, accountId: String) async throws -> String { "" }
    public func enqueueExistingDraft(draftId: String, threadId: String?, toSummary: String, subject: String,
                                     sendAfter: Date?, accountId: String) async throws -> String { "" }
    public func flush() async -> [AccountSyncFailure] { [] }
    public func flushIgnoringHolds() async -> [AccountSyncFailure] { [] }
    public func retry(id: String) async {}
    public func cancel(id: String) async {}
    public func undo(id: String) async -> Bool { false }
    public func prepareDraft(id: String) async -> OutboxDraftOpening { .unavailable }
    public func discard(id: String) async -> Bool { false }
    public func entries(accounts: Set<String>) async -> [OutboxUIEntry] { [] }
}

/// For test doubles that never list a row waiting for the user's OK. `LiveOutbox` implements both.
public extension Outboxing {
    func prepareDraft(id: String) async -> OutboxDraftOpening { .unavailable }
    func discard(id: String) async -> Bool { false }
}

/// What Open Draft found (`Outboxing.prepareDraft`).
public enum OutboxDraftOpening: Equatable, Sendable {
    /// Read from Gmail: compose may open this message of this account as a draft.
    case ready(messageID: String, accountId: String)
    /// Gmail has no such draft any more: only Discard is offered.
    case gone
    /// Gmail could not be asked: try again later.
    case unavailable
}
