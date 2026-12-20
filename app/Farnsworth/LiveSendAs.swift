import FarnsworthUI
import GmailAPI
import GmailSync

/// The app's live implementation of FarnsworthUI's `SendAsListing`, over the foundation
/// `SendAsManager` (GRE-199). Two plain value types mapped field by field, because `FarnsworthUI`
/// links only the MailStore product and cannot see `SendAsAddress`.
///
/// Per account (GRE-512): each call builds the named account's own silent-token api, the same shape
/// as `LiveLabels`, so opening a compose window can never pop a consent window (GRE-181's gate) and
/// never lists another account's addresses.
struct LiveSendAs: SendAsListing {
    let auth: AccountAuth

    /// Unverified aliases are dropped HERE rather than in the picker, so nothing downstream has to
    /// remember the rule. Gmail refuses a send from a `pending` alias, and offering one would put the
    /// message through the whole outbox retry ladder before failing.
    func addresses(accountId: String) async throws -> [SendAsIdentity] {
        let oauth = await auth.oauth(for: accountId)
        let api = LiveGmailAPI(tokenProvider: SilentTokenProvider(oauth: oauth), account: accountId)
        return try await SendAsManager(api: api).list()
            .filter(\.isVerified)
            .map {
                SendAsIdentity(email: $0.email, displayName: $0.displayName,
                               signatureHTML: $0.signatureHTML, isPrimary: $0.isPrimary,
                               isVerified: $0.isVerified, isDefault: $0.isDefault)
            }
    }
}
