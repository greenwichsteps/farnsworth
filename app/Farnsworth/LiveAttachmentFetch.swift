import Foundation
import FarnsworthUI
import GmailAPI
import GmailSync
import MailStore

/// The app's live implementation of FarnsworthUI's `AttachmentFetching` (GRE-292): fetches one
/// received attachment's bytes via the foundation `AttachmentFetcher` (`messages.attachments.get` +
/// base64url decode), so a forward compose can re-attach the original message's files. Best-effort —
/// errors return nil and that attachment is skipped. Constructed with the same silent-token api
/// instance sync/flush/compose use, so an on-open fetch never triggers an interactive sign-in.
struct LiveAttachmentFetch: AttachmentFetching {
    let auth: AccountAuth

    /// **Uses the CALLER's account** (GRE-205, Task 6), same reasoning as `LiveBodyFetch`: the received
    /// attachment strip and the forward re-attach both know the message's account already (from
    /// `ReadingMessage.accountId`, or the forwarded message's own `accountId` for `ComposeModel`'s
    /// re-attach, fix round 1: that is a READ of a message whose owner is in hand, not the GRE-512
    /// single-account rule, which only covers `Composer`'s own draft WRITES), so this no longer looks it
    /// up itself. Nothing is written here, so a mispairing would have cost a missing attachment on a
    /// forward rather than a misfiled row, but a missing attachment is still silent, which is exactly
    /// what naming the account explicitly removes.
    func fetchAttachment(messageID: String, accountId: String, attachmentID: String) async -> Data? {
        let oauth = await auth.oauth(for: accountId)
        let api = LiveGmailAPI(tokenProvider: SilentTokenProvider(oauth: oauth), account: accountId)
        return try? await AttachmentFetcher(api: api).fetch(Attachment(id: attachmentID, messageId: messageID))
    }
}
