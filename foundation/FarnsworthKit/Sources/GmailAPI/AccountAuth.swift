import Foundation

/// One OAuth identity per account, and exactly one (GRE-205).
///
/// **The uniqueness is a correctness property, not a cache.** A `GoogleOAuth` holds the access token
/// it last obtained; two instances for one account each refresh on their own schedule, doubling the
/// refresh traffic and leaving two live access tokens for one mailbox, either of which a later
/// refresh can invalidate under the other. The failure that produces — a request rejected for no
/// reason a log can explain — is the kind that gets diagnosed as a network problem for a week.
///
/// The registry is also where the legacy account id is applied, so a caller that goes through it does
/// not have to know which account predates multi-account. `GoogleOAuth.init` stays public and the CLI
/// still builds one directly, so this is a place to get it right rather than a guarantee nobody can
/// get it wrong.
///
/// **Uniqueness is a property of the INSTANCE, so the instance has to be held.** Two `AccountAuth`
/// values vend two providers for the same account and buy nothing at all; the app keeps one on
/// `AppServices` for the life of the process.
///
/// One provider does not by itself serialise refreshes — `GoogleOAuth.refreshedToken` suspends
/// between reading its cache and writing it, so two concurrent silent calls on one instance can still
/// both hit Google. That is pre-existing and bounded (both tokens are valid); what this type rules
/// out is the unbounded version, where two instances also disagree about which is current.
public actor AccountAuth {
    private let legacyAccountID: String
    private var providers: [String: GoogleOAuth] = [:]
    /// Where every account's grants go (GRE-383): the store, keyed by account.
    private var grantObserver: (@Sendable (String, [String]) async -> Void)?

    /// `legacyAccountID` is `MailStore.Account.migratedID`; `GmailAPI` depends on nothing and cannot
    /// name that type, so the caller supplies it. `AccountIdentityTests` pins the two together.
    public init(legacyAccountID: String = GoogleOAuth.defaultAccountID) {
        self.legacyAccountID = legacyAccountID
    }

    public func oauth(for accountID: String) -> GoogleOAuth {
        if let existing = providers[accountID] { return existing }
        let made = GoogleOAuth(accountID: accountID, legacyAccountID: legacyAccountID,
                               grantObserver: Self.observer(grantObserver, for: accountID))
        providers[accountID] = made
        return made
    }

    /// Every account's grants, to one place (the store). Applies to providers made before and after.
    ///
    /// **Each provider's closure captures its OWN account id**, fixed when it is made, so a grant is
    /// only ever reported under the account whose token carried it. Filing one account's grant under
    /// another would switch services on for an account Google never granted them to.
    public func observeGrants(_ observer: @escaping @Sendable (String, [String]) async -> Void) async {
        grantObserver = observer
        // The loop walks a copy of `providers`. The awaits can interleave with `oauth(for:)`, which is
        // safe because it wires anything it makes from `grantObserver`, already set above.
        for (id, provider) in providers {
            if let wired = Self.observer(observer, for: id) { await provider.observeGrants(wired) }
        }
    }

    private static func observer(_ observer: (@Sendable (String, [String]) async -> Void)?,
                                 for accountID: String) -> (@Sendable ([String]) async -> Void)? {
        guard let observer else { return nil }
        return { scopes in await observer(accountID, scopes) }
    }

    /// Drop an account's credentials, from memory AND from the Keychain.
    ///
    /// The instance goes too, so a later `oauth(for:)` under the same id starts genuinely signed out.
    /// Keeping it would leave an access token alive for an account the user just removed, valid until
    /// it expires on its own.
    ///
    /// **The instance is removed BEFORE the await, and the order is the whole correctness of this
    /// method.** An actor is re-entrant across a suspension, so clearing the map afterwards leaves a
    /// window where another task calls `oauth(for:)`, is handed the instance being forgotten, and
    /// keeps it after the map is emptied — two providers for one account, which is the one thing this
    /// type exists to prevent. The escaped instance also keeps a live ACCESS token for an account the
    /// user just removed, usable until it expires on its own.
    ///
    /// Three paths write a Keychain entry: the interactive `accessToken()`, `reauthorize` (Sign In
    /// Again) and `grantMore` (Connect), each after the user finishes in the browser. One of them can
    /// still be waiting there when the account is removed, holding the instance this drops.
    /// `forgetCredentials()` counts the forget, and each of them keeps nothing if the count moved
    /// while it waited (GRE-383), so a removed account's credentials are never written back.
    public func forget(accountID: String) async {
        let provider = providers.removeValue(forKey: accountID)
            ?? GoogleOAuth(accountID: accountID, legacyAccountID: legacyAccountID)
        await provider.forgetCredentials()
    }
}
