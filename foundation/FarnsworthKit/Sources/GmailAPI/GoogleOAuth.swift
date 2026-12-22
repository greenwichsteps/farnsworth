import Foundation
import AppKit
import CryptoKit
import Security
import Network

// Google OAuth 2.0 for a Desktop client: PKCE + loopback redirect.
// Promoted from the spike probe. Reference:
// https://developers.google.com/identity/protocols/oauth2/native-app
//
// Flow: generate a PKCE verifier/challenge, start a loopback listener on an
// ephemeral 127.0.0.1 port, open the consent page in the default browser, catch
// the redirect (?code=...), validate state, exchange the code for tokens. The
// refresh token is cached in the Keychain so later runs skip the browser until it
// expires (7 days in testing mode).
public actor GoogleOAuth: GmailTokenProvider {
    struct Tokens {
        var accessToken: String
        var refreshToken: String?
        var expiry: Date
        /// The `scope` field of the reply that carried this token, split on spaces: what Google says
        /// this token may do (GRE-383). Nil when the reply did not say, which is NOT "nothing granted".
        var grantedScopes: [String]? = nil
        /// The reply's `id_token`, a JWT Google issues when `openid` was granted (GRE-284). The relay
        /// verifies it; the app only reads its `exp` to know when to ask again.
        var idToken: String? = nil
    }

    /// Thrown by `idToken()` when Google's reply carried none: the account never granted `openid`
    /// and `email` (it signed in before GRE-284), so only signing in again can supply one.
    public struct NoIDToken: Error, Equatable, LocalizedError {
        public init() {}
        public var errorDescription: String? { "Sign in again to let Farnsworth confirm this address." }
    }

    /// How much life an ID token must have left to be handed out without asking Google again.
    private static let idTokenMargin: TimeInterval = 5 * 60

    /// Whether `jwt` stays valid for more than `idTokenMargin`. Reads `exp` from the payload (middle
    /// segment, base64url, padding optional) and checks no signature: the relay does that. A token
    /// whose payload cannot be read counts as expired.
    static func idTokenIsLive(_ jwt: String, now: Date = Date()) -> Bool {
        let parts = jwt.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3 else { return false }
        var b64 = parts[1].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        b64 += String(repeating: "=", count: (4 - b64.count % 4) % 4)
        guard let data = Data(base64Encoded: b64),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let exp = (obj["exp"] as? NSNumber)?.doubleValue else { return false }
        return Date(timeIntervalSince1970: exp) > now.addingTimeInterval(idTokenMargin)
    }

    /// Gmail's three scopes (read and modify, drafts and send, settings; GRE-203) then the identity
    /// pair, `openid` and the address (GRE-284), which is what makes Google issue an ID token.
    /// `AccountServices.gmailScopes` and `identityScopes` in MailStore spell the same lists, since
    /// GmailAPI cannot import MailStore; `AccountGrantTests.testServiceScopesAgree` (GmailSyncTests)
    /// pins that they agree.
    public static let defaultScopes = ["gmail.modify", "gmail.compose", "gmail.settings.basic"]
        .map { "https://www.googleapis.com/auth/" + $0 }
        + ["openid", "https://www.googleapis.com/auth/userinfo.email"]
    /// What the next interactive sign-in asks for (GRE-383). The caller sets Gmail's scopes plus the
    /// account's switched-on services before signing in.
    private var requestedScopes = GoogleOAuth.defaultScopes
    /// Told every time a token reply names its scopes (the store keeps them per account).
    private var grantObserver: (@Sendable ([String]) async -> Void)?
    /// The scopes the last reply that named any reported. Held apart from `cached` so a later reply
    /// that omits `scope` (Google may) does not erase what an earlier one said.
    private var lastGranted: [String]?

    public func setRequestedScopes(_ scopes: [String]) { requestedScopes = scopes }
    public func observeGrants(_ observer: @escaping @Sendable ([String]) async -> Void) { grantObserver = observer }
    /// The scopes Google last reported for this account's token, or nil if no reply has said.
    public func lastGrantedScopes() -> [String]? { lastGranted }

    private let tokenEndpoint = URL(string: "https://oauth2.googleapis.com/token")!
    private var cached: Tokens?
    /// Google has refused this account's refresh token (`invalid_grant`): revoked, expired, or a
    /// Testing-mode project's seven days up. Remembered so the silent path fails at once with
    /// `SignInExpired` instead of asking Google again on every sync tick; only a completed interactive
    /// sign-in clears it (founder, 2026-09-29).
    private var expired = false
    /// How many times this account's credentials were forgotten (the account removed). An
    /// interactive sign-in or a refresh notes it before its network wait and keeps nothing if it
    /// changed meanwhile: otherwise a Connect or Sign In Again still open in the browser when the user
    /// removed the account would write a refresh token back for an account that no longer exists, and
    /// the next sign-in under the same id (the migrated account's is fixed) would open the removed
    /// mailbox without asking.
    private var forgets = 0
    /// How many times an interactive sign-in kept new tokens. A refresh that started before one must
    /// not overwrite it with the older token or report the older, narrower grant over the new one.
    private var keeps = 0

    /// How a token request reaches Google. INTERNAL so a test can answer as Google would (a 400
    /// `invalid_grant`, a 500, no network) and so reach the classification this actor exists to get
    /// right, which a private `URLSession.shared` call made unreachable: the lesson `LoopbackListener`
    /// already taught (GRE-270). Production never replaces it.
    typealias TokenTransport = @Sendable (URLRequest) async throws -> (Data, URLResponse)
    private var transport: TokenTransport = { try await URLSession.shared.data(for: $0) }

    /// Test only: answer token requests with `transport`, and hold `refreshToken` in memory so the
    /// refresh path runs without reading or writing the real keychain.
    func useForTesting(transport: @escaping TokenTransport, refreshToken: String) {
        self.transport = transport
        cached = Tokens(accessToken: "", refreshToken: refreshToken, expiry: .distantPast)
    }

    /// Which account this instance signs in and refreshes (GRE-205). One `GoogleOAuth` per account:
    /// the cached token, the Keychain entry and the browser sign-in all belong to exactly one, and
    /// sharing an instance between two accounts would hand one account's access token to the other.
    ///
    /// `nonisolated` because it never changes after init, so asking an instance which account it is
    /// must not require awaiting whatever network call it is in the middle of.
    public nonisolated let accountID: String
    /// This account's Keychain entry, resolved once at init. Derived from two immutable inputs, so it
    /// is `nonisolated` for the same reason `accountID` is — and so a test can read it without
    /// touching the real Keychain.
    nonisolated let keychainAccount: String
    /// This account's own Google client's Keychain entry (`app/own-client-design.md`).
    nonisolated let ownClientKeychainAccount: String

    /// The account a caller that names none is talking about, and the account holding the legacy
    /// Keychain key. It is `MailStore.Account.migratedID` spelled again rather than referenced:
    /// `GmailAPI` deliberately depends on nothing, so it cannot see that type.
    /// `AccountIdentityTests` in GmailSyncTests is what stops the two drifting apart.
    public static let defaultAccountID = "primary"

    /// Defaults reproduce the single-account behaviour exactly, so every existing caller is
    /// unchanged and the founder's stored token is still found where it was left.
    ///
    /// `legacyAccountID` is a parameter rather than a constant because the caller owns the question
    /// of which account predates multi-account, and here that caller is the store.
    public init(accountID: String = GoogleOAuth.defaultAccountID,
                legacyAccountID: String = GoogleOAuth.defaultAccountID) {
        self.init(accountID: accountID, legacyAccountID: legacyAccountID, grantObserver: nil)
    }

    /// `AccountAuth` hands its grant observer in here, at construction, so there is no moment when
    /// another caller holds this instance and a refresh can go unreported (wiring it with an await
    /// after the registry handed the instance out would leave that window open).
    init(accountID: String, legacyAccountID: String, grantObserver: (@Sendable ([String]) async -> Void)?) {
        self.accountID = accountID
        self.keychainAccount = Keychain.refreshTokenAccount(forAccountID: accountID, legacyID: legacyAccountID)
        self.ownClientKeychainAccount = Keychain.ownClientAccount(forAccountID: accountID)
        self.grantObserver = grantObserver
    }

    /// Forget this account's stored credentials. Removing an account has to reach the Keychain, or
    /// the next account added under the same id would silently inherit the old one's token — the
    /// in-memory `cached` alone is not where a token survives a relaunch.
    public func forgetCredentials() {
        forgets += 1
        cached = nil
        expired = false
        lastGranted = nil
        Keychain.delete(account: keychainAccount)
        Keychain.delete(account: ownClientKeychainAccount)
    }

    // MARK: which Google client

    /// This account's own Google client, or nil when it uses the built-in one. Read from the Keychain
    /// on every request rather than held, so a change reaches the next request with no rebuild.
    public func ownClient() -> OAuthClient? {
        guard let json = Keychain.get(account: ownClientKeychainAccount) else { return nil }
        return try? JSONDecoder().decode(OAuthClient.self, from: Data(json.utf8))
    }

    /// Sets (or, with nil, clears) this account's own client. Adding an account sets it before the
    /// browser opens; the add's failure path forgets it with the rest (`forgetCredentials`). An
    /// EXISTING account moves through `reauthorize(switching:)` instead, which keeps it only once the
    /// new sign-in opened the same mailbox.
    public func setOwnClient(_ client: OAuthClient?) {
        guard let client else { Keychain.delete(account: ownClientKeychainAccount); return }
        guard let data = try? JSONEncoder().encode(client) else { return }
        Keychain.set(String(decoding: data, as: UTF8.self), account: ownClientKeychainAccount)
    }

    /// The client every token request for this account names.
    private func client() -> OAuthClient { ownClient() ?? .builtIn }

    /// What moving an existing account to another client asks for.
    public enum ClientSwitch: Equatable, Sendable {
        case ownClient(OAuthClient)
        case builtIn

        var client: OAuthClient {
            switch self {
            case .ownClient(let c): return c
            case .builtIn: return .builtIn
            }
        }
    }

    // Returns a valid access token from cache or a Keychain refresh, else opens the browser. An
    // EXPIRED sign-in also opens the browser, since signing in again is the only cure; a network or
    // server failure throws instead, because a browser cannot fix those.
    public func accessToken() async throws -> String {
        do {
            if let t = try await refreshedToken() { return t }
        } catch is SignInExpired {
            // fall through to a fresh interactive sign-in
        }
        let since = forgets
        let t = try await signIn(scopes: requestedScopes, client: client())
        try adoptUnconfirmed(t, since: since)
        return t.accessToken
    }

    // Non-interactive: a token from cache or a Keychain refresh only. Never opens a browser.
    // Used by the app for sync and the triage flush so neither surprises the user (GRE-266).
    //
    // Throws `SignInExpired` when Google has refused the refresh token, `OAuthError.notAuthenticated`
    // when there is no token at all, and the underlying error (a `URLError`, an HTTP 5xx) when the
    // refresh merely could not reach Google. Those used to be one `notAuthenticated`: a network blip
    // and a dead sign-in read the same, and nothing could tell a tester which one to fix
    // (founder, 2026-09-29).
    public func accessTokenSilent() async throws -> String {
        if let t = try await refreshedToken() { return t }
        throw OAuthError.notAuthenticated
    }

    /// `accessTokenSilent`, skipping the cached access token: after Gmail refused it with a 401
    /// (review 4-accounts-signin #4). Still never opens a browser.
    public func accessTokenSilentRefreshed() async throws -> String {
        if let t = try await refreshedToken(force: true) { return t }
        throw OAuthError.notAuthenticated
    }

    /// Whether this account has a sign-in to use, which is what launch asks before choosing between
    /// the mailbox and onboarding. False only when there is no token or Google has refused it. A
    /// refresh that could not reach Google (offline, a 5xx) still counts as signed in: the mail is
    /// local, sync reports the outage, and onboarding cannot fix a network. Answering "did the
    /// refresh succeed" instead sent every offline launch to the sign-in screen (2026-10-15).
    ///
    /// **Waits on Google at most `signInCheckLimit`** (2026-12-20). Launch asks this before the window
    /// shows any mail, and a network that HANGS rather than fails (a captive portal, a proxy that never
    /// answers) held the window on a spinner until URLSession's 60 s timeout, over mail already on disk.
    /// A refresh still running at the limit counts as signed in, as offline does; it is left to finish
    /// (not canceled), so a token it brings back is still kept for the sync that follows.
    public func hasSignIn() async -> Bool {
        let refresh = Task { () -> Bool in
            do { return try await self.refreshedToken() != nil }
            catch is SignInExpired { return false }
            catch { return true }
        }
        let race = SignInCheckRace()
        return await withCheckedContinuation { continuation in
            race.arm(continuation)
            let limit = Self.signInCheckLimit
            let timer = Task {
                try? await Task.sleep(for: limit)
                race.finish(true)
            }
            Task {
                race.finish(await refresh.value)
                timer.cancel()
            }
        }
    }

    /// How long `hasSignIn` waits on Google. A healthy token refresh takes well under a second; past
    /// this the network is stalled, and the mailbox opens from disk while sync reports the outage.
    static let signInCheckLimit: Duration = .seconds(2)

    /// Interactive sign-in for an account whose sign-in expired, keeping its id, its keychain entry
    /// and so all of its mail (founder, 2026-09-29).
    ///
    /// The new tokens are stored ONLY if `confirm` accepts their access token, which the caller uses
    /// to ask Gmail whose mailbox it opens: a tester who picks a different Google account in the
    /// chooser must not have that account's token filed under this account's mail. On a throw nothing
    /// changes, the old (dead) token stays, and the account still reads as needing sign-in.
    ///
    /// With `switching`, the sign-in goes through that client instead (moving the account to its own
    /// client, or back to ours), and the switch is kept together with the tokens, only if `confirm`
    /// passes: a refresh token works only with the client that issued it.
    public func reauthorize(switching: ClientSwitch? = nil,
                            confirm: @Sendable (String) async throws -> Void) async throws {
        let since = forgets
        let t = try await signIn(scopes: requestedScopes, client: switching?.client ?? client())
        try await adoptIfConfirmed(t, since: since, switching: switching, confirm: confirm)
    }

    /// Ask Google for more scopes on this account (GRE-383), keeping what it already granted
    /// (`include_granted_scopes`) and naming the account (`login_hint`). The hint is only a hint: the
    /// user can still pick another Google account on Google's page, so the result goes through the
    /// same mailbox check as `reauthorize`.
    public func grantMore(scopes: [String], loginHint: String,
                          confirm: @Sendable (String) async throws -> Void) async throws {
        let since = forgets
        let t = try await signIn(scopes: scopes, client: client(), loginHint: loginHint, incremental: true)
        try await adoptIfConfirmed(t, since: since, confirm: confirm)
    }

    /// Where the forget count stands, for a caller about to wait on the network (`since:` below).
    /// INTERNAL: the public paths take it themselves; a test takes it to forget in between.
    func credentialGeneration() -> Int { forgets }

    /// Keep `t` only if `confirm` accepts its access token (the mailbox check). Used by `reauthorize`
    /// and `grantMore`, so a different Google account picked in the chooser changes nothing: no
    /// token kept, no Keychain write, no grant reported. Nor if the account was removed since `since`
    /// was noted (before the browser opened): the result is dropped and the caller hears
    /// `accountRemoved`. The check runs after `confirm`'s await and before `keep`, with no suspension
    /// between, so a removal cannot slip in after it. INTERNAL so a test can reach it without a browser.
    func adoptIfConfirmed(_ t: Tokens, since: Int, switching: ClientSwitch? = nil,
                          confirm: @Sendable (String) async throws -> Void) async throws {
        try await confirm(t.accessToken)
        guard forgets == since else { throw OAuthError.accountRemoved }
        switch switching {
        case .ownClient(let c)?: setOwnClient(c)
        case .builtIn?: setOwnClient(nil)
        case nil: break
        }
        keep(t)
        await report(t)
    }

    /// The interactive sign-in of `accessToken()` (first sign-in, Add Account): its tokens are kept
    /// but its grant is NOT reported, because nobody has yet confirmed whose mailbox they open. The
    /// caller confirms afterwards (`confirmSignedIn`) and only then records the grant itself, from
    /// `lastGrantedScopes()`. Reporting here would file a wrong chooser pick's grant under this
    /// account. Dropped, like `adoptIfConfirmed`, if the account was removed since `since`.
    /// INTERNAL so a test can reach it without a browser.
    func adoptUnconfirmed(_ t: Tokens, since: Int) throws {
        guard forgets == since else { throw OAuthError.accountRemoved }
        keep(t)
        remember(t)
    }

    /// Gives this instance's sign-in (its tokens, grant and own client) to `other`, then forgets it
    /// here (review 4-accounts-signin #1). For the welcome screen's sign-in, which runs under the first
    /// account's id: when that account was removed and the mailbox chosen is a remaining signed-out
    /// account's, the sign-in is that account's. Nothing to give (no sign-in held) gives nothing.
    public func handOver(to other: GoogleOAuth) async {
        guard let t = cached else { return }
        let client = ownClient()
        let granted = lastGranted
        await other.receive(t, client: client, granted: granted)
        forgetCredentials()
    }

    private func receive(_ t: Tokens, client: OAuthClient?, granted: [String]?) {
        setOwnClient(client)
        keep(t)
        if let granted { lastGranted = granted }
    }

    /// A completed interactive sign-in becomes this account's credentials.
    private func keep(_ t: Tokens) {
        keeps += 1
        cached = t
        expired = false
        if let r = t.refreshToken { Keychain.set(r, account: keychainAccount) }
    }

    /// Review Focus 1: only a reply that SAID which scopes it carries counts. A reply without `scope`
    /// leaves the last known grant alone rather than reading as "nothing granted", which would switch
    /// every service off.
    private func remember(_ t: Tokens) {
        guard let scopes = t.grantedScopes, !scopes.isEmpty else { return }
        lastGranted = scopes
    }

    /// Remember the grant and tell the observer. Only for a token whose account is known: a refresh of
    /// this account's own refresh token, or a sign-in that passed the mailbox check.
    private func report(_ t: Tokens) async {
        remember(t)
        guard let scopes = t.grantedScopes, !scopes.isEmpty, let observer = grantObserver else { return }
        await observer(scopes)
    }

    /// An ID token for this account that stays valid for more than five minutes: the cached one, or
    /// one from a refresh (GRE-284). Goes through `refreshedToken`, so it shares the forget and
    /// sign-in guards and the `invalid_grant` path (`SignInExpired`) with every other refresh.
    /// Throws `NoIDToken` when Google's reply has none, and `OAuthError.notAuthenticated` when there
    /// is no sign-in to refresh.
    public func idToken() async throws -> String {
        if let id = cached?.idToken, Self.idTokenIsLive(id) { return id }
        guard try await refreshedToken(force: true) != nil else { throw OAuthError.notAuthenticated }
        guard let id = cached?.idToken else { throw NoIDToken() }
        return id
    }

    /// A usable access token, or nil when there is no refresh token to use. Throws `SignInExpired`
    /// when Google refuses the refresh token, and anything else the refresh raised when it could not
    /// reach Google or got a server error, which may pass on its own. `force` skips the cached access
    /// token, for a caller that needs what only a refresh reply carries.
    private func refreshedToken(force: Bool = false) async throws -> String? {
        if !force, let t = cached, t.expiry > Date().addingTimeInterval(60) { return t.accessToken }
        guard !expired else { throw SignInExpired() }
        guard let saved = cached?.refreshToken ?? Keychain.get(account: keychainAccount) else { return nil }
        let since = (forgets: forgets, keeps: keeps)
        // While the refresh waited, the account may have been removed (nothing to return) or signed in
        // again (return that sign-in's token). Either way this refresh's own result is stale: it must
        // not be cached, reported over a newer grant, or mark the new sign-in expired.
        func superseded() -> String?? {
            if forgets != since.forgets { return .some(nil) }
            if keeps != since.keeps { return .some(cached?.accessToken) }
            return nil
        }
        do {
            let t = try await refreshTokens(using: saved)
            if let answer = superseded() { return answer }
            cached = t
            await report(t)
            return t.accessToken
        } catch let failure as TokenEndpointError
                    where failure.isInvalidGrant || (failure.isClientRefused && ownClient() != nil) {
            // An account on its OWN client that Google no longer accepts (deleted or reset in the
            // Cloud console) is the user's to fix too, by signing in through another client (review
            // 4-accounts-signin #4). Ours refused is not: signing in again cannot change it.
            if let answer = superseded() { return answer }
            expired = true
            throw SignInExpired()
        }
    }

    /// The consent page's URL. Pure, so what each kind of sign-in asks Google for is testable.
    ///
    /// A first sign-in shows the chooser: `select_account` so ADDING a second account can actually be
    /// a second account (GRE-205).
    ///
    /// DOCUMENTED: `prompt` takes a space-delimited list; `select_account` is "prompt the user to
    /// select an account"; `consent` is what guarantees a refresh token comes back, so it stays in
    /// both kinds. What is NOT documented anywhere is whether a chooser appears WITHOUT it, and that
    /// is the argument, rather than any belief about when Google skips it. Adding a second account
    /// cannot rest on undocumented behaviour, and the cost of asking is one click.
    ///
    /// A wrong pick here is no longer a silent corruption: `LiveAuth.signInInteractively` confirms the
    /// mailbox and discards the credentials before anything syncs with them, and `reauthorize` and
    /// `grantMore` keep nothing the mailbox check refuses (`adoptIfConfirmed`).
    ///
    /// An incremental request (GRE-383) names the account (`login_hint`, so no chooser) and keeps what
    /// it already granted (Google's `include_granted_scopes`), so the reply's `scope` is the whole
    /// grant, not just the new part.
    static func authorizationURL(clientID: String, redirect: String, scopes: [String], challenge: String,
                                 state: String, loginHint: String?, incremental: Bool) -> URL {
        var comps = URLComponents(string: "https://accounts.google.com/o/oauth2/v2/auth")!
        var items: [URLQueryItem] = [
            .init(name: "client_id", value: clientID),
            .init(name: "redirect_uri", value: redirect),
            .init(name: "response_type", value: "code"),
            .init(name: "scope", value: scopes.joined(separator: " ")),
            .init(name: "code_challenge", value: challenge),
            .init(name: "code_challenge_method", value: "S256"),
            .init(name: "state", value: state),
            .init(name: "access_type", value: "offline"),
            .init(name: "prompt", value: incremental ? "consent" : "select_account consent"),
        ]
        if incremental { items.append(.init(name: "include_granted_scopes", value: "true")) }
        if let loginHint { items.append(.init(name: "login_hint", value: loginHint)) }
        comps.queryItems = items
        return comps.url!
    }

    private func signIn(scopes: [String], client: OAuthClient, loginHint: String? = nil,
                        incremental: Bool = false) async throws -> Tokens {
        let verifier = Self.randomURLSafe(32)
        let challenge = Self.codeChallenge(for: verifier)
        let state = Self.randomURLSafe(16)

        let listener = LoopbackListener()
        let port = try await listener.start()
        let redirect = "http://127.0.0.1:\(port)"

        let url = Self.authorizationURL(clientID: client.clientId, redirect: redirect, scopes: scopes,
                                        challenge: challenge, state: state, loginHint: loginHint,
                                        incremental: incremental)
        // The Bool is discarded deliberately, and named rather than ignored so the compiler stops
        // warning about it. A false here means the system could not open a browser at all, which the
        // user sees as a sign-in that never arrives, but the flow below already handles that: the
        // loopback wait resolves on cancellation or its 900 s backstop (GRE-270), so there is nothing
        // useful to do with the value that is not already done.
        _ = await MainActor.run { NSWorkspace.shared.open(url) }

        SignInLog.log.notice("sign-in: started, waiting for Google (incremental=\(incremental, privacy: .public))")
        let code: String
        do {
            code = try await listener.waitForCode(expectedState: state)
        } catch let error as OAuthError {
            SignInLog.log.notice("sign-in: wait ended without a code: \(String(describing: error), privacy: .public)")
            throw error
        }
        do {
            let tokens = try await exchange(code: code, verifier: verifier, redirect: redirect, client: client)
            SignInLog.log.notice("sign-in: finished")
            return tokens
        } catch {
            SignInLog.log.error("sign-in: Google refused the code exchange: \(type(of: error), privacy: .public)")
            throw error
        }
    }

    private func exchange(code: String, verifier: String, redirect: String,
                          client: OAuthClient) async throws -> Tokens {
        try await tokenRequest([
            "code": code,
            "client_id": client.clientId,
            "client_secret": client.clientSecret,
            "redirect_uri": redirect,
            "grant_type": "authorization_code",
            "code_verifier": verifier,
        ])
    }

    private func refreshTokens(using refreshToken: String) async throws -> Tokens {
        let client = client()
        var t = try await tokenRequest([
            "refresh_token": refreshToken,
            "client_id": client.clientId,
            "client_secret": client.clientSecret,
            "grant_type": "refresh_token",
        ])
        if t.refreshToken == nil { t.refreshToken = refreshToken } // refresh responses omit it
        return t
    }

    private func tokenRequest(_ params: [String: String]) async throws -> Tokens {
        var req = URLRequest(url: tokenEndpoint)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.httpBody = params
            .map { "\($0.key)=\($0.value.addingPercentEncoding(withAllowedCharacters: .urlQueryValueAllowed) ?? $0.value)" }
            .joined(separator: "&")
            .data(using: .utf8)

        let (data, resp) = try await transport(req)
        if let http = resp as? HTTPURLResponse, http.statusCode >= 400 {
            throw TokenEndpointError(status: http.statusCode, body: data,
                                     ourClient: params["client_id"] == OAuthClient.builtIn.clientId)
        }
        struct Resp: Decodable {
            let access_token: String; let refresh_token: String?; let expires_in: Double; let scope: String?
            let id_token: String?
        }
        let r = try JSONDecoder().decode(Resp.self, from: data)
        return Tokens(accessToken: r.access_token, refreshToken: r.refresh_token,
                      expiry: Date().addingTimeInterval(r.expires_in),
                      grantedScopes: r.scope.map { $0.split(separator: " ").map(String.init) },
                      idToken: r.id_token)
    }

    // MARK: PKCE
    private static func randomURLSafe(_ bytes: Int) -> String {
        var d = Data(count: bytes)
        _ = d.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, bytes, $0.baseAddress!) }
        return d.base64EncodedString().urlSafeBase64()
    }
    private static func codeChallenge(for verifier: String) -> String {
        Data(SHA256.hash(data: Data(verifier.utf8))).base64EncodedString().urlSafeBase64()
    }
}

// Local loopback server: accepts one HTTP request, extracts ?code=, replies, and stops.
// Continuation state (`continuation`, `cancelled`, `expectedState`) is guarded by `lock`, because it
// is now touched from the .main-queue network callbacks AND from task cancellation AND from the
// timeout, on arbitrary threads. `listener` is written once in `start()` and only read afterwards, and
// `NWListener.cancel()` is itself thread-safe. @unchecked Sendable asserts that to Swift 6.
//
// INTERNAL, not private, on purpose: the cancel and timeout paths are the substance of GRE-270 and a
// `private` class cannot be reached even by `@testable`. That inaccessibility is precisely why those
// paths shipped untested — twice. None of it needs the network (`listener` is nil until `start()`).
final class LoopbackListener: @unchecked Sendable {
    private var listener: NWListener?
    private var continuation: CheckedContinuation<String, Error>?
    private var expectedState: String?
    /// The continuation is now resumed from THREE places — the network callback, task cancellation,
    /// and the timeout — on arbitrary threads. Resuming a `CheckedContinuation` twice is a crash, so
    /// take-and-nil under a lock; whoever wins is the only one that resumes.
    private let lock = NSLock()
    private var cancelled = false
    /// A redirect's result that came before `awaitRedirect` installed its continuation. The installer
    /// takes it, as it does `cancelled`, instead of parking on a listener that already has its answer.
    private var early: Result<String, Error>?
    /// `finish` ran once; a second result (a duplicate request) is dropped.
    private var finished = false
    /// For tests: `waitForCode` has started (its state is set), so a request now is checked against it.
    var isWaiting: Bool { lock.withLock { expectedState != nil } }
    /// The wait gave up (timeout or Cancel) and the port now only answers late arrivals.
    private var expired = false

    /// How long Google's pages get before the wait gives up. 15 minutes, not 5 (founder, 2026-12-16):
    /// two-step verification can outlast 5, and Cancel already ends an abandoned wait at once.
    static let defaultTimeout: Duration = .seconds(900)
    /// How long the port stays open after the wait gives up, ONLY to answer a late redirect with
    /// `LoopbackPage.expired` instead of leaving the browser on "127.0.0.1 refused to connect"
    /// (founder, 2026-12-16). Its code is never read or used.
    var lateWindow: Duration = .seconds(3600)

    func start() async throws -> Int {
        // Bind to the loopback interface only, so no other host on the network can
        // reach the redirect listener and deliver a forged authorization code.
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: params)
        self.listener = listener
        return try await withCheckedThrowingContinuation { cont in
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if let port = listener.port?.rawValue { cont.resume(returning: Int(port)) }
                    else { cont.resume(throwing: OAuthError.noPort) }
                case .failed(let e): cont.resume(throwing: e)
                default: break
                }
            }
            listener.newConnectionHandler = { [weak self] conn in self?.handle(conn) }
            listener.start(queue: .main)
        }
    }

    /// Wait for the OAuth redirect. Resolves on the redirect, on task cancellation, or on the backstop
    /// timeout — never never (GRE-270). Closing the consent tab sends NOTHING to the loopback, so
    /// without the latter two this parked forever and the app sat on a spinner until force-quit.
    /// The timeout is deliberately long: it is a leak backstop, not the UX. The UX is the Cancel button,
    /// which cancels this task and resolves immediately.
    func waitForCode(expectedState: String, timeout: Duration = LoopbackListener.defaultTimeout) async throws -> String {
        // Under the lock: this runs on the global executor while `handle` reads it on .main.
        lock.withLock { self.expectedState = expectedState }   // scoped: plain lock() is async-unavailable
        return try await withThrowingTaskGroup(of: String.self) { group in
            group.addTask { try await self.awaitRedirect() }
            group.addTask {
                do {
                    try await Task.sleep(for: timeout)
                } catch {
                    // The sleep was CANCELLED, not elapsed. Rethrow as `.canceled` so BOTH children
                    // agree: `group.next()` returns whichever finishes first, so without this a caller
                    // saw `.canceled` or `CancellationError` depending purely on scheduling. That
                    // nondeterminism made a test flaky ~11% of runs and, worse, is the kind of contract
                    // a caller cannot branch on safely.
                    throw OAuthError.canceled
                }
                self.abandon(.timedOut)
                throw OAuthError.timedOut
            }
            defer { group.cancelAll() }   // whichever finishes first cancels the other
            return try await group.next()!
        }
    }

    private func awaitRedirect() async throws -> String {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<String, Error>) in
                lock.lock()
                if cancelled {
                    lock.unlock()
                    c.resume(throwing: OAuthError.canceled)   // cancelled before we could install
                    return
                }
                if let early {
                    self.early = nil
                    lock.unlock()
                    c.resume(with: early)   // the redirect came before we could install
                    return
                }
                continuation = c
                lock.unlock()
            }
        } onCancel: {
            abandon(.canceled)
        }
    }

    private func handle(_ conn: NWConnection) {
        conn.start(queue: .main)
        conn.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, _, _ in
            guard let self else { return }
            let query = data.flatMap { String(data: $0, encoding: .utf8) }.map(Self.parseQuery) ?? [:]

            func reply(ok: Bool) {
                send(ok ? LoopbackPage.success : LoopbackPage.failure,
                     head: ok ? "HTTP/1.1 200 OK" : "HTTP/1.1 400 Bad Request")
            }
            func send(_ body: String, head: String) {
                let resp = "\(head)\r\nContent-Length: \(body.utf8.count)\r\nContent-Type: text/html\r\nConnection: close\r\n\r\n\(body)"
                conn.send(content: resp.data(using: .utf8), completion: .contentProcessed { _ in conn.cancel() })
            }

            // After the wait gave up, every request gets the same page, whatever it carries.
            if self.lock.withLock({ self.expired }) {
                SignInLog.log.notice("sign-in: a redirect arrived after the wait ended; answered with the late page")
                send(LoopbackPage.expired, head: "HTTP/1.1 200 OK")
                return
            }
            let expected = self.lock.withLock { self.expectedState ?? "" }
            switch LoopbackRoute.classify(query: query, expectedState: expected) {
            case .success(let code):
                reply(ok: true)
                self.finish(.success(code))
            case .failure(let error):   // mismatched state, or a denied/aborted-consent `?error=` redirect
                reply(ok: false)
                self.finish(.failure(error))
            case .keepWaiting:          // favicon/other: keep listening for the real redirect
                reply(ok: false)
            }
        }
    }

    func finish(_ result: Result<String, Error>) {
        lock.lock()
        let first = !finished
        finished = true
        let c = continuation
        continuation = nil
        // Nobody waiting yet: keep the first result for the installer. A later one is a duplicate.
        if c == nil, first, !cancelled { early = result }
        lock.unlock()
        listener?.cancel()
        c?.resume(with: result)
    }

    /// Abandon the wait (task cancellation, or the backstop timeout). Safe to call from any thread, at
    /// any time — including BEFORE `waitForCode` has installed its continuation, which is why the
    /// `cancelled` flag exists: the installer checks it and resumes immediately rather than parking
    /// forever on a listener that has already been torn down.
    func abandon(_ error: OAuthError) {
        lock.lock()
        cancelled = true
        let firstEnd = !expired
        expired = true
        let c = continuation
        continuation = nil
        lock.unlock()
        // The port stays open for `lateWindow`, answering only with the late page, then closes. The
        // task holds `self` strongly, which is what keeps the listener (and its weak handler) alive
        // after the sign-in that made it has returned. Scheduled once: a timeout also cancels the
        // redirect child, which lands here a second time.
        if firstEnd {
            let window = lateWindow
            Task { [self] in
                try? await Task.sleep(for: window)
                listener?.cancel()
            }
        }
        c?.resume(throwing: error)
    }

    private static func parseQuery(_ request: String) -> [String: String] {
        guard let line = request.split(separator: "\r\n").first,
              let path = line.split(separator: " ").dropFirst().first,
              let items = URLComponents(string: "http://127.0.0.1\(path)")?.queryItems else { return [:] }
        return Dictionary(items.compactMap { item in item.value.map { (item.name, $0) } },
                          uniquingKeysWith: { a, _ in a })
    }
}

/// Google refused this account's stored sign-in (`invalid_grant` on refresh): it was revoked, it
/// expired, or the project is in Testing mode, whose refresh tokens last seven days. Only signing in
/// again fixes it (founder, 2026-09-29).
///
/// PUBLIC, unlike `OAuthError`, because the layers that must tell this apart from "Gmail is
/// unreachable" (sync's per-account failures, the status bar, Settings) cannot see `OAuthError`.
public struct SignInExpired: Error, Equatable, LocalizedError {
    public init() {}
    public var errorDescription: String? { "Your Google sign-in has expired. Sign in again." }

    /// True for this error, however deep a caller wrapped it. It is thrown as-is today; the helper
    /// is the one place that question is answered, so no caller re-derives it with a string match.
    public static func matches(_ error: Error) -> Bool { error is SignInExpired }
}

/// A 4xx or 5xx from Google's token endpoint. Its `error` field is what says WHY: `invalid_grant` on a
/// refresh means the refresh token is dead (`SignInExpired`); anything else (`invalid_client`, a 5xx)
/// is not the user's to fix by signing in. Pure so the classification is testable without a network.
struct TokenEndpointError: Error, LocalizedError, Equatable {
    let status: Int
    /// Google's own `error` code, when the body carried one.
    let code: String?
    /// The body, which Google writes for developers; kept as the description, as it always was.
    let text: String

    /// Whether the refused request carried OUR client, not one the person made in Google Cloud.
    let ourClient: Bool

    init(status: Int, body: Data, ourClient: Bool = true) {
        self.status = status
        self.ourClient = ourClient
        struct Body: Decodable { let error: String? }
        code = (try? JSONDecoder().decode(Body.self, from: body))?.error
        text = String(data: body, encoding: .utf8) ?? "HTTP \(status)"
    }

    var isInvalidGrant: Bool { code == "invalid_grant" }
    /// Google no longer accepts the client itself (review 4-accounts-signin #4).
    var isClientRefused: Bool { ["invalid_client", "deleted_client", "unauthorized_client"].contains(code ?? "") }
    /// Google's text, except when it refuses the client itself: an account on its own client turns that
    /// into `SignInExpired` before it gets here, so what remains is OUR client, which only a newer
    /// Farnsworth can fix (founder, 2026-12-17: "Update only").
    var errorDescription: String? { isClientRefused && ourClient ? Self.clientRefusedText : text }
    static let clientRefusedText = "This version of Farnsworth can't sign in. Update it."
}

enum OAuthError: Error, Equatable, LocalizedError {
    case noPort, noCode, stateMismatch, notAuthenticated, accessDenied, canceled, timedOut
    /// The account was removed while its sign-in waited on the browser (GRE-383).
    case accountRemoved
    // User-facing text (the sign-in failure card shows `localizedDescription`); without this it fell
    // back to the technical "The operation couldn't be completed. (GmailAPI.OAuthError error N.)".
    var errorDescription: String? {
        switch self {
        case .accessDenied:     return "Sign-in was canceled."
        case .canceled:         return "Sign-in was canceled."
        case .timedOut:         return "Sign-in timed out. Please try again."
        case .notAuthenticated: return "You're not signed in."
        case .stateMismatch:    return "Sign-in couldn't be verified. Please try again."
        case .noPort, .noCode:  return "Sign-in didn't complete. Please try again."
        case .accountRemoved:   return "This account was removed from Farnsworth."
        }
    }
}

/// The decision the loopback listener makes for one incoming redirect request, extracted from the NW
/// plumbing so it can be unit-tested (GRE-270). See `LoopbackRoute.classify`.
enum LoopbackOutcome: Equatable {
    case success(code: String)
    case failure(OAuthError)
    case keepWaiting
}

enum LoopbackRoute {
    static func classify(query: [String: String], expectedState: String) -> LoopbackOutcome {
        // Only a request carrying THIS sign-in's state is Google's answer. Anything else on the Mac (or a web
        // page guessing the port) could otherwise end the sign-in with a wrong state or a bare `?error=`
        // (security review, 2026-12-08); it is ignored, and the 900 s backstop and Cancel still bound the wait.
        // Before `waitForCode` sets this sign-in's state there is none, and an empty one must match nothing:
        // the port is open from `start()`, and a request carrying `state=` would otherwise be taken as the
        // answer (security review, 2026-12-21, on the listener keeping an early result).
        guard !expectedState.isEmpty, query["state"] == expectedState else { return .keepWaiting }
        if let code = query["code"] { return .success(code: code) }
        // Google redirects to the loopback with `?error=access_denied&state=...` when the user denies or
        // aborts consent. No code will ever arrive, so finish with a failure, otherwise the sign-in
        // spinner hangs forever (GRE-270).
        if query["error"] != nil { return .failure(.accessDenied) }
        return .keepWaiting   // favicon / partial / other stray request: keep listening
    }
}

private extension String {
    func urlSafeBase64() -> String {
        replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

private extension CharacterSet {
    static var urlQueryValueAllowed: CharacterSet {
        var cs = CharacterSet.alphanumerics
        cs.insert(charactersIn: "-._~")
        return cs
    }
}

/// Resumes `GoogleOAuth.hasSignIn` once, for whichever ends first: the refresh or the time limit.
private final class SignInCheckRace: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Bool, Never>?
    func arm(_ continuation: CheckedContinuation<Bool, Never>) { lock.withLock { self.continuation = continuation } }
    func finish(_ answer: Bool) {
        let waiting: CheckedContinuation<Bool, Never>? = lock.withLock {
            defer { continuation = nil }
            return continuation
        }
        waiting?.resume(returning: answer)
    }
}
