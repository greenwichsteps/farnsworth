import FarnsworthUI
import GmailAPI
import GmailSync
import MailStore

/// The app's live `Authenticating`: the ONE interactive path in the whole app (GRE-266). Everything
/// else — sync, the triage flush, compose, the outbox — goes through `SilentTokenProvider`.
///
/// **One instance answers `hasSilentCredentials` for every account** (GRE-205): it resolves each
/// account's `GoogleOAuth` through `AccountAuth` rather than holding one, because `SessionModel.start()`
/// asks it about every row in `store.accounts()`, not only the one this instance was built for.
/// `accountID` is kept for exactly one purpose: `signInInteractively(services:)` is still the SINGLE
/// interactive path, scoped to whichever account triggered it (today always the migrated account; a second
/// account's sign-in belongs to the future Accounts pane).
struct LiveAuth: Authenticating {
    let auth: AccountAuth
    let accountID: String
    let store: MailStore
    /// Built from this account's `oauth` and nothing else, which is what `AccountManager.adopt`
    /// requires: the whole check turns on `selfAddress()` describing THIS sign-in.
    let api: any GmailAPIClient

    /// Sign in, then confirm the mailbox is the one this account actually is (GRE-205).
    ///
    /// **The confirmation belongs here, before the caller reaches the first sync.** Google's account
    /// chooser is the user's, and since the consent URL asks for `select_account` a wrong pick is one
    /// click away on every re-auth. By the time `accessToken()` returns, the refresh token for
    /// whatever account was chosen is already in THIS account's Keychain entry, so a wrong pick that
    /// gets past this point means the next sync ingests a different mailbox's mail under an id that
    /// owns none of it — and nothing downstream can detect or undo that. Checking after the sync
    /// would report the damage rather than prevent it.
    ///
    /// **Any failure to confirm discards the credentials, not only a refusal.** The first cut kept
    /// them when the CHECK itself failed, reasoning that it would run again next time. It would not:
    /// the "Try Again" on the failure card goes through `SessionModel.retry()` to `start()`, which
    /// asks `hasSilentCredentials()` and enters the mailbox directly — it never comes back through
    /// this method. An unverified token would have sat in the Keychain refreshing perfectly, and the
    /// next launch or retry would have synced with it. So an unverifiable token is treated as a wrong
    /// one. The cost is one more trip through the browser, for a user who is already in front of it.
    ///
    /// **The grant is recorded only after the mailbox is confirmed** (GRE-383): until then nobody
    /// knows whose grant it is, and recording it first would file a wrong chooser pick's scopes under
    /// this account. A grant without Gmail (the user unticked it on Google's consent screen) is
    /// refused, and its credentials are discarded like any other sign-in that cannot be used. The
    /// services become exactly `services`, and the Connect banner counts as answered.
    func signInInteractively(services: Set<GoogleService>) async throws {
        try await signInInteractively(services: services, client: nil)
    }

    var clientReader: any GoogleClientReading { LiveGoogleClientReader() }

    /// With `client`, through the user's own Google client (`app/own-client-design.md`): set before the
    /// browser opens, and put back as it was if the sign-in fails. Without one the account keeps
    /// whatever client it had (signing in again after an expiry).
    func signInInteractively(services: Set<GoogleService>, client: GoogleClientCredentials?) async throws {
        let oauth = await auth.oauth(for: accountID)
        let before = await oauth.ownClient()
        if let client { await oauth.setOwnClient(LiveGoogleClientReader.client(client)) }
        do {
            try await signIn(oauth: oauth, services: services)
        } catch {
            if client != nil { await oauth.setOwnClient(before) }
            throw error
        }
    }

    private func signIn(oauth: GoogleOAuth, services: Set<GoogleService>) async throws {
        await oauth.setRequestedScopes(AccountServices.requestedScopes(services))
        _ = try await oauth.accessToken()   // interactive; the token is in the Keychain when it returns
        // Gmail unticked on Google's consent screen: say so, before the mailbox check reads the
        // profile and fails with Gmail's 403 instead. Nothing is recorded; the grant is nobody's yet.
        if AccountManager.refusesGmail(await oauth.lastGrantedScopes()) {
            await oauth.forgetCredentials()
            throw AccountManager.AccountError.gmailAccessNotGranted
        }
        let manager = AccountManager(store: store)
        // The first account removed and the rest signed out (review 4-accounts-signin #1): the mailbox
        // chosen may be one of those, which is that account signing back in. Its sign-in is then
        // handed to it, and everything below is recorded for it.
        let owner = try await manager.confirmWelcomeSignIn(
            accountID: accountID, api: api,
            isSignedOut: { [auth] id in !(await auth.oauth(for: id).hasSignIn()) }
        ) { await oauth.forgetCredentials() }
        var signedIn = oauth
        if owner != accountID {
            signedIn = await auth.oauth(for: owner)
            await oauth.handOver(to: signedIn)
        }
        do {
            // SETS the services: onboarding showed every switch, seeded from this account's own
            // (`SessionModel.onboardingServices`), so one left off there is off.
            try await manager.recordSignIn(accountID: owner, granted: await signedIn.lastGrantedScopes(),
                                           chosen: services)
        } catch {
            await signedIn.forgetCredentials()
            throw error
        }
    }

    /// `hasSignIn`, not "did a silent refresh succeed": offline, that read as signed out and every
    /// launch without a network opened onboarding (2026-10-15).
    func hasSilentCredentials(accountID: String) async -> Bool {
        await auth.oauth(for: accountID).hasSignIn()
    }
}
