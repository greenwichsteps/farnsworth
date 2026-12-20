import GmailAPI

/// The token provider for the app's API client: non-interactive, so sync and the
/// triage flush never open a browser. Only the explicit "Sign in" button (LiveAuth) does.
struct SilentTokenProvider: GmailTokenProvider {
    let oauth: GoogleOAuth
    func accessToken() async throws -> String { try await oauth.accessTokenSilent() }
    /// After Gmail's 401: a refreshed token, still never a browser (review 4-accounts-signin #4).
    func accessTokenAfterRejection() async throws -> String { try await oauth.accessTokenSilentRefreshed() }
}
