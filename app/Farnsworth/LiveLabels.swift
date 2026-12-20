import FarnsworthUI
import GmailAPI
import GmailSync
import MailStore

/// The app's live implementation of FarnsworthUI's `LabelManaging`, over the foundation
/// `LabelManager` (GRE-192, GRE-217). `FarnsworthUI` links only the MailStore product and cannot see
/// `LabelManager`, so the crossing happens here.
///
/// It rides the SAME silent-token api as sync, flush and compose, so managing labels can never pop a
/// consent window (GRE-181's gate). Each call writes the store itself, which is why the pane can
/// re-read locally rather than waiting for a sync.
struct LiveLabels: LabelManaging {
    let auth: AccountAuth
    let store: MailStore

    /// One manager per call, for the account the call names (GRE-511). Token caching lives in
    /// `AccountAuth`; nothing here falls back to another account. Same shape as `LiveBodyFetch` and
    /// `LiveRawSource`.
    private func manager(_ accountId: String) async -> LabelManager {
        let oauth = await auth.oauth(for: accountId)
        let api = LiveGmailAPI(tokenProvider: SilentTokenProvider(oauth: oauth), account: accountId)
        return LabelManager(api: api, store: store, accountId: accountId)
    }

    @discardableResult
    func create(name: String, accountId: String) async throws -> String {
        try await manager(accountId).create(name: name).id
    }

    func rename(id: String, accountId: String, to name: String) async throws {
        try await manager(accountId).update(labelID: id, name: name)
    }

    func setColour(id: String, accountId: String, background: String) async throws {
        try await manager(accountId).update(labelID: id, background: background)
    }

    func setVisibility(id: String, accountId: String, inLabelList: LabelVisibility.InLabelList?,
                       inMessageList: LabelVisibility.InMessageList?) async throws {
        try await manager(accountId).update(labelID: id, inLabelList: inLabelList, inMessageList: inMessageList)
    }

    func delete(id: String, accountId: String) async throws { try await manager(accountId).delete(labelID: id) }
}
