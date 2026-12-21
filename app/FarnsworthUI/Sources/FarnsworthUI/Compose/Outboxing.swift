import Foundation

public struct OutboxUIEntry: Identifiable, Sendable, Equatable {
    public let id: String, to: String, subject: String, status: String
    public let error: String?
    public init(id: String, to: String, subject: String, status: String, error: String?) {
        self.id = id; self.to = to; self.subject = subject; self.status = status; self.error = error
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
    /// Take a queued message back during its hold. False means the send already went, which the
    /// caller must report rather than swallow. Unlike `cancel`, the Gmail draft is kept.
    func undo(id: String) async -> Bool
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
    public func entries(accounts: Set<String>) async -> [OutboxUIEntry] { [] }
}
