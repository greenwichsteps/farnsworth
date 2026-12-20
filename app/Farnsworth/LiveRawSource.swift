import Foundation
import FarnsworthUI
import GmailAPI
import GmailSync

/// The app's live implementation of FarnsworthUI's `RawSourceFetching` (GRE-476 View Raw Source):
/// one message's original RFC 2822 bytes via the foundation `RawMessageFetcher`.
///
/// Throwing, unlike `LiveBodyFetch`. A body fetch is best-effort because failing it leaves the pane
/// with what it had; this is an explicit request with a sheet open waiting for it, so the error has
/// to reach the viewer rather than become an empty document.
///
/// **Uses the CALLER's account** (GRE-205, final review), same shape as `LiveBodyFetch` and
/// `LiveAttachmentFetch`: `RawSourceSheet` (View Raw Source) and `ComposeModel.attachOriginal`
/// (Forward as Attachment) both know the message's own account already, so this builds credentials
/// for the account it is told rather than the one `api` was constructed with. On a colliding id, a
/// single shared `api` would fetch (or attach and send to a third party) the WRONG account's message.
struct LiveRawSource: RawSourceFetching {
    let auth: AccountAuth
    func rawSource(messageID: String, accountId: String) async throws -> String {
        let api = await gmailAPI(for: accountId)
        return try await RawMessageFetcher(api: api).raw(messageID: messageID)
    }
    func rawData(messageID: String, accountId: String) async throws -> Data {
        let api = await gmailAPI(for: accountId)
        return try await RawMessageFetcher(api: api).rawData(messageID: messageID)
    }
    private func gmailAPI(for accountId: String) async -> any GmailAPIClient {
        let oauth = await auth.oauth(for: accountId)
        return LiveGmailAPI(tokenProvider: SilentTokenProvider(oauth: oauth), account: accountId)
    }
}
