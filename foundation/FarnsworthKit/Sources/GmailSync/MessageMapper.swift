import Foundation
import GmailAPI
import MailStore

public enum MessageMapper {
    /// `accountId` (fix round 1 on GRE-205 Task 8): stamped onto the message, its thread AND every one
    /// of its labels, so nothing coming out of this mapper carries a placeholder account a future
    /// reader could mistake for real. Before this, only the message and thread were re-stamped by
    /// `SyncEngine.ingest` after the fact; the labels kept whatever this function gave them. The actual
    /// DB write was never wrong (`MailStore.replaceLabels` links under ITS OWN `accountId` parameter,
    /// never `MessageLabel.accountId`, `PerAccountSyncTests.testIngestedMailIsFiledUnderTheAccountThatSyncedIt`
    /// pins that), but the in-memory `MessageLabel` values themselves were silently claiming
    /// `Account.migratedID` regardless of which account was actually syncing.
    public static func message(_ m: GmailMessageMeta, accountId: String) -> (message: Message, labels: [MessageLabel], thread: StoredThread) {
        let headers = Dictionary(
            (m.payload?.headers ?? []).map { ($0.name.lowercased(), $0.value) },
            uniquingKeysWith: { first, _ in first })
        let date = m.internalDate.flatMap { Double($0) }.map { Date(timeIntervalSince1970: $0 / 1000) }
        // The metadata sync returns headers only (format=metadata has no MIME parts), so we infer
        // attachments from the top-level Content-Type: a multipart/mixed wraps the body plus one or more
        // attachment parts. Robust for real FILE attachments (always multipart/mixed); best-effort
        // otherwise — it under-counts inline cid: images (multipart/related) and over-counts some
        // multipart/mixed messages that carry no user file (calendar invites, certain signed/receipt
        // mail). BodyFetcher computes the precise flag (from the format=full parts) when a message is
        // opened, but note upsertMessages is a full-column upsert: a later metadata re-ingest of THIS
        // message (e.g. a delta label change) rewrites hasAttachments back to this heuristic value, so
        // for the list indicator the heuristic is effectively authoritative, not BodyFetcher.
        let hasAttachments = (headers["content-type"] ?? "").lowercased().contains("multipart/mixed")
        let reply = ReplyHeaders(headers: m.payload?.headers ?? [])
        let unsubscribe = UnsubscribeHeaders(headers: m.payload?.headers ?? [])
        let msg = Message(
            id: m.id, threadId: m.threadId,
            sender: headers["from"], toRecipients: headers["to"], cc: headers["cc"], bcc: headers["bcc"],
            subject: headers["subject"], snippet: m.snippet, internalDate: date,
            sizeEstimate: m.sizeEstimate, hasAttachments: hasAttachments,
            messageIdHeader: reply?.messageId, referencesHeader: reply?.references, replyToHeader: reply?.replyTo,
            listUnsubscribeHeader: unsubscribe?.listUnsubscribe, listUnsubscribePostHeader: unsubscribe?.post,
            senderAuthenticated: SenderAuthentication.confirmed(headers: m.payload?.headers ?? []),
            accountId: accountId)
        let labels = (m.labelIds ?? []).map { MessageLabel(messageId: m.id, labelId: $0, accountId: accountId) }
        let thread = StoredThread(id: m.threadId, lastMessageDate: date, accountId: accountId)
        return (msg, labels, thread)
    }

    /// `accountId` (GRE-511, mirroring `message(_:accountId:)` above): every label built here is
    /// stamped with the account whose credentials fetched it, so `LabelManager` and `SyncEngine` write
    /// each label under its own account rather than a placeholder a future reader could mistake for
    /// real.
    public static func label(_ l: GmailLabel, accountId: String) -> Label {
        Label(id: l.id, name: l.name ?? l.id, type: l.type ?? "user",
              textColor: l.color?.textColor, bgColor: l.color?.backgroundColor,
              messageListVisibility: l.messageListVisibility,
              labelListVisibility: l.labelListVisibility, accountId: accountId)
    }
}
