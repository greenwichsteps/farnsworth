import SwiftUI

/// The seam `ComposeModel` uses for draft persistence + reply-context (sending itself now goes
/// through `Outboxing` — the durable send outbox, GRE-297). The app injects a live implementation
/// over the foundation's `Composer` (GmailSync); `FarnsworthUI` stays `MailStore`-only and never
/// imports GmailSync/GmailAPI directly (see `MutationFlushing` for the same pattern).
///
/// **Every call names the account it acts in** (GRE-512). A draft lives in exactly one Gmail account, and
/// the live implementation builds that account's credentials per call; there is no default and no
/// fallback, because a draft written to, or a reply context read from, the wrong mailbox is a message
/// that later sends from the wrong mailbox.
public protocol MailComposing: Sendable {
    /// `inReplyTo`/`references` are the threading headers (GRE-512 Task 6): a reply's first autosave
    /// passes the reply's; a new message, a forward and an account move pass nil/[].
    func saveDraft(to: [String], cc: [String], bcc: [String], subject: String, text: String?, html: String?, attachments: [ComposeAttachment], threadId: String?, from: String?, inReplyTo: String?, references: [String], accountId: String) async throws -> DraftWrite
    /// `inReplyTo`/`references` are the threading headers (GRE-512 Tasks 5-6). Every write of a reply,
    /// or of a reopened draft that is one, passes them, because this call replaces Gmail's whole copy:
    /// the pre-send write, every autosave and a discard's write-back alike.
    @discardableResult
    func updateDraft(id: String, to: [String], cc: [String], bcc: [String], subject: String, text: String?, html: String?, attachments: [ComposeAttachment], threadId: String?, from: String?, inReplyTo: String?, references: [String], accountId: String) async throws -> DraftWrite
    func deleteDraft(id: String, accountId: String) async throws
    /// The message draft `id` holds in Gmail right now (GRE-198). Any write, from any client, gives a
    /// draft a new message id, so one that differs from this window's last write means the draft was
    /// changed elsewhere. Nil when Gmail names none.
    func draftMessageID(id: String, accountId: String) async throws -> String?
    /// Brings Gmail's newer copy of draft `draftId` (message `messageID`) into the store, so it can be
    /// opened in place of this window's (GRE-198, Use Gmail's version).
    func adoptDraftVersion(draftId: String, messageID: String, accountId: String) async throws
    /// Keep Mine wrote over Gmail's version (GRE-198): Gmail deleted that message, so its local copy,
    /// which a sync may have brought in, goes too, unless it is the one the draft holds.
    func dropReplacedDraftCopy(messageID: String, draftId: String, accountId: String) async throws
    func resolveDraftID(messageID: String, accountId: String) async throws -> String?
    /// A message's own In-Reply-To and References as Gmail holds them (GRE-512 Task 6), read in
    /// `accountId` with that account's credentials. Edit Draft reads its draft's with it.
    func threadingHeaders(messageID: String, accountId: String) async throws -> ThreadingHeaders
    /// `selfAddress` is the SENDING account's own address, which reply-all drops from the recipients.
    func replyContext(parentID: String, all: Bool, selfAddresses: Set<String>, accountId: String) async throws -> ReplyContext
}

/// What a draft write left in Gmail (GRE-198): the draft, and the message it holds now, which is
/// what a later look at the draft compares against.
public struct DraftWrite: Sendable, Equatable {
    public let draftId: String
    public let messageId: String?
    public init(draftId: String, messageId: String?) { self.draftId = draftId; self.messageId = messageId }
}

/// No-op default so the environment always has a value even before the app injects a live
/// implementation (mirrors `NoFlush` for `MutationFlushing`). Every call throws, so a misrouted
/// draft / reply-context call fails loudly instead of silently no-oping.
public struct NoComposing: MailComposing {
    public init() {}
    struct NotConfigured: Error {}
    public func saveDraft(to: [String], cc: [String], bcc: [String], subject: String, text: String?, html: String?, attachments: [ComposeAttachment], threadId: String?, from: String?, inReplyTo: String?, references: [String], accountId: String) async throws -> DraftWrite { throw NotConfigured() }
    public func updateDraft(id: String, to: [String], cc: [String], bcc: [String], subject: String, text: String?, html: String?, attachments: [ComposeAttachment], threadId: String?, from: String?, inReplyTo: String?, references: [String], accountId: String) async throws -> DraftWrite { throw NotConfigured() }
    public func deleteDraft(id: String, accountId: String) async throws { throw NotConfigured() }
    public func draftMessageID(id: String, accountId: String) async throws -> String? { throw NotConfigured() }
    public func adoptDraftVersion(draftId: String, messageID: String, accountId: String) async throws { throw NotConfigured() }
    public func dropReplacedDraftCopy(messageID: String, draftId: String, accountId: String) async throws { throw NotConfigured() }
    public func resolveDraftID(messageID: String, accountId: String) async throws -> String? { throw NotConfigured() }
    public func threadingHeaders(messageID: String, accountId: String) async throws -> ThreadingHeaders { throw NotConfigured() }
    public func replyContext(parentID: String, all: Bool, selfAddresses: Set<String>, accountId: String) async throws -> ReplyContext { throw NotConfigured() }
}

private struct MailComposingKey: EnvironmentKey {
    static let defaultValue: any MailComposing = NoComposing()
}
private struct SelfAddressKey: EnvironmentKey {
    static let defaultValue: String? = nil
}
private struct OutboxingKey: EnvironmentKey {
    static let defaultValue: any Outboxing = NoOutbox()
}
private struct SendAsListingKey: EnvironmentKey {
    static let defaultValue: any SendAsListing = NoSendAs()
}

/// Injected from the app target (mirrors `\.palette`): `FarnsworthApp` builds `LiveCompose` over
/// the foundation `Composer` and resolves `selfAddress` once the session reaches `.ready` (i.e. AFTER
/// sign-in), then sets both here so `RootView` can build a `ComposeModel` without `FarnsworthUI`
/// importing GmailSync/GmailAPI. `selfAddress` is the FIRST account's address and only the list's
/// "me" rendering reads it; compose reads the sending account's own `Account.email` (GRE-512).
public extension EnvironmentValues {
    var composing: any MailComposing {
        get { self[MailComposingKey.self] }
        set { self[MailComposingKey.self] = newValue }
    }
    var selfAddress: String? {
        get { self[SelfAddressKey.self] }
        set { self[SelfAddressKey.self] = newValue }
    }
    var outbox: any Outboxing {
        get { self[OutboxingKey.self] }
        set { self[OutboxingKey.self] = newValue }
    }
    /// The From addresses and their Gmail signatures (GRE-199).
    var sendAs: any SendAsListing {
        get { self[SendAsListingKey.self] }
        set { self[SendAsListingKey.self] = newValue }
    }
}
