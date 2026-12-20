import Foundation
import FarnsworthUI
import GmailAPI
import GmailSync
import MailStore

/// The app's live implementation of FarnsworthUI's `BodyFetching` (GRE-377): fetches one message's
/// full body via the foundation `BodyFetcher` (format=full + ReceivedMIME parse) and caches it in the
/// store, so the reading pane / draft prefill render real content instead of blank. Best-effort —
/// errors are swallowed (the store keeps whatever it had). Constructed with the same silent-token api
/// instance sync/flush/compose use, so an on-open fetch never triggers an interactive sign-in.
struct LiveBodyFetch: BodyFetching {
    let auth: AccountAuth
    let store: MailStore
    /// GRE-188: where the fetch saves the message's embedded `cid:` images, under the app's Caches.
    let inlineImageDirectory: URL

    /// **Uses the CALLER's account** (GRE-205, Task 6): the coordinator and the reading pane both know
    /// which account a message belongs to (from `MailTarget`/`ReadingMessage.accountId`), so the seam
    /// no longer guesses. Through one shared api, a second account's message requested from the first
    /// account's mailbox would find Gmail does not have it there (a 404 swallowed into a permanently
    /// blank reading pane), and every row the fetch caches would be filed under the wrong account.
    func fetchBody(messageID: String, accountId: String) async {
        let oauth = await auth.oauth(for: accountId)
        let api = LiveGmailAPI(tokenProvider: SilentTokenProvider(oauth: oauth), account: accountId)
        _ = try? await BodyFetcher(api: api, store: store, inlineImageDirectory: inlineImageDirectory,
                                   accountId: accountId)
            .fetchBody(messageID: messageID)
    }
}
