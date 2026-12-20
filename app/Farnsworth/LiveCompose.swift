import FarnsworthUI
import GmailAPI
import GmailSync
import MailStore
import Compose

/// The app's live implementation of FarnsworthUI's MailComposing: draft persistence + reply-context,
/// dispatched to the foundation's `Composer`. Sending itself no longer goes through here:
/// `ComposeModel` enqueues to the durable send outbox (`LiveOutbox` / GRE-297).
///
/// **One `Composer` per call, for the account the call names** (GRE-512), the same shape as
/// `LiveLabels`, `LiveBodyFetch` and `LiveRawSource`. Each is built on that account's own silent-token
/// credentials (token caching lives in `AccountAuth`, so this costs no extra token fetch), which is
/// also what keeps compose from ever popping a consent window (GRE-181's gate). Nothing here falls
/// back to another account: a draft written to the wrong mailbox is a message that later sends from it.
struct LiveCompose: MailComposing {
    let auth: AccountAuth
    let store: MailStore

    private func composer(_ accountId: String) async -> Composer {
        let oauth = await auth.oauth(for: accountId)
        let api = LiveGmailAPI(tokenProvider: SilentTokenProvider(oauth: oauth), account: accountId)
        return Composer(api: api, store: store, accountId: accountId)
    }

    func saveDraft(to: [String], cc: [String], bcc: [String], subject: String, text: String?, html: String?, attachments: [ComposeAttachment], threadId: String?, from: String?, inReplyTo: String?, references: [String], accountId: String) async throws -> DraftWrite {
        let ref = try await composer(accountId).saveDraft(to: to, cc: cc, bcc: bcc, subject: subject, text: text, html: html, attachments: attachments.map(Self.map), threadId: threadId, from: from, inReplyTo: inReplyTo, references: references)
        return DraftWrite(draftId: ref.draftId, messageId: ref.messageId)
    }
    func updateDraft(id: String, to: [String], cc: [String], bcc: [String], subject: String, text: String?, html: String?, attachments: [ComposeAttachment], threadId: String?, from: String?, inReplyTo: String?, references: [String], accountId: String) async throws -> DraftWrite {
        let ref = try await composer(accountId).updateDraft(id: id, to: to, cc: cc, bcc: bcc, subject: subject, text: text, html: html, attachments: attachments.map(Self.map), threadId: threadId, from: from, inReplyTo: inReplyTo, references: references)
        return DraftWrite(draftId: ref.draftId, messageId: ref.messageId)
    }
    func draftMessageID(id: String, accountId: String) async throws -> String? {
        try await composer(accountId).draftMessageID(ofDraft: id)
    }
    func adoptDraftVersion(draftId: String, messageID: String, accountId: String) async throws {
        try await composer(accountId).adoptDraftVersion(draftId: draftId, messageID: messageID)
    }
    func dropReplacedDraftCopy(messageID: String, draftId: String, accountId: String) async throws {
        try await composer(accountId).dropReplacedDraftCopy(messageID: messageID, draftId: draftId)
    }
    func deleteDraft(id: String, accountId: String) async throws { try await composer(accountId).deleteDraft(id: id) }

    func resolveDraftID(messageID: String, accountId: String) async throws -> String? {
        try await composer(accountId).draftID(forMessageID: messageID)
    }

    func threadingHeaders(messageID: String, accountId: String) async throws -> ThreadingHeaders {
        let h = try await composer(accountId).threadingHeaders(ofMessageID: messageID)
        return ThreadingHeaders(inReplyTo: h.inReplyTo, references: h.references)
    }

    func replyContext(parentID: String, all: Bool, selfAddresses: Set<String>, accountId: String) async throws -> ReplyContext {
        let c = try await composer(accountId).replyContext(toMessageID: parentID, all: all, selfAddresses: selfAddresses)
        return ReplyContext(to: c.to, cc: c.cc, subject: c.subject, inReplyTo: c.inReplyTo, references: c.references, threadId: c.threadId)
    }

    private static func map(_ a: ComposeAttachment) -> OutgoingAttachment {
        OutgoingAttachment(filename: a.filename, mimeType: a.mimeType, data: a.data, contentID: a.contentID)
    }
}
