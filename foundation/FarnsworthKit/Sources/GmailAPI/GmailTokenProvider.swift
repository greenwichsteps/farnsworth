public protocol GmailTokenProvider: Sendable {
    func accessToken() async throws -> String
    /// A token after Gmail refused the last one with a 401 (review 4-accounts-signin #4): a fresh one
    /// from a refresh, never the cached one. A token revoked at myaccount.google.com is refused at
    /// once while it still looks unexpired here; the refresh then says whether the sign-in itself is
    /// gone (`SignInExpired`). A provider with nothing to refresh answers `accessToken()`.
    func accessTokenAfterRejection() async throws -> String
}

public extension GmailTokenProvider {
    func accessTokenAfterRejection() async throws -> String { try await accessToken() }
}
