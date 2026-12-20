import Foundation
import FarnsworthUI
import GmailAPI
import GmailSync
import MailStore

/// `AccountManaging` over the per-account auth that has existed since the 2026-09-23 slice.
///
/// **Almost everything here is already built and must not be reimplemented.** `AccountAuth` vends one
/// `GoogleOAuth` per account id, `Keychain.refreshTokenAccount` gives a new account its own entry,
/// the consent URL already asks `select_account`, and `AccountManager.confirmSignedIn` already
/// detects both duplicate-mailbox cases and forgets the credentials itself. This is the wiring.
struct LiveAccountManagement: AccountManaging {
    let auth: AccountAuth
    let store: MailStore
    /// GRE-284: a removed account is unregistered from the push relay first, while its row (address,
    /// scopes) and credentials still exist. Nil in a build without push.
    var push: PushRegistrar? = nil

    func addAccount(services: Set<GoogleService>) async throws -> String {
        try await addAccount(services: services, client: nil)
    }

    var clientReader: any GoogleClientReading { LiveGoogleClientReader() }

    func usesOwnClient(id: String) async -> Bool {
        await ownClient(id: id) != nil
    }

    func ownClient(id: String) async -> GoogleClientCredentials? {
        await auth.oauth(for: id).ownClient().map(LiveGoogleClientReader.credentials)
    }

    /// Moves an existing account to its own client, or back to ours (`app/own-client-design.md`), by
    /// signing in again through it. `GoogleOAuth.reauthorize(switching:)` keeps the switch and the new
    /// tokens together, and only once the sign-in opened the same mailbox. Moving to its own client
    /// unregisters it from the relay first, while it can still prove itself with our client; if the
    /// move then fails, the next push refresh registers it again.
    func switchClient(id: String, to client: GoogleClientCredentials?) async throws {
        let oauth = await auth.oauth(for: id)
        let manager = AccountManager(store: store)
        // Held first, so the refresh the removal sets off cannot register it again while Google's page
        // is open; released however the move ends.
        if client != nil {
            await push?.hold(accountID: id)
            await push?.remove(accountID: id)
        }
        do {
            await oauth.setRequestedScopes(try await manager.scopesForSignIn(accountID: id))
            let target: GoogleOAuth.ClientSwitch = client.map { .ownClient(LiveGoogleClientReader.client($0)) } ?? .builtIn
            try await oauth.reauthorize(switching: target) { accessToken in
                let address = try await LiveGmailAPI(tokenProvider: FixedToken(value: accessToken)).selfAddress()
                try await manager.confirmSameMailbox(accountID: id, signedInAs: address)
                // Cancel pressed while Google's answer was being checked still leaves the old client.
                try Task.checkCancellation()
            }
        } catch {
            await push?.release(accountID: id)
            throw error
        }
        await push?.release(accountID: id)
    }

    func addAccount(services: Set<GoogleService>, client: GoogleClientCredentials?) async throws -> String {
        // A fresh opaque id, never derived from the address: `Account.id` is stable while an address
        // is not, and a Workspace rename must not orphan a mailbox. `refresh_token_account_<uuid>`
        // also cannot collide with the grandfathered `refresh_token_compose` key.
        //
        // On a fresh Mac, before any sign-in, the store's only row is the migration's placeholder: the
        // add is then the first sign-in, under that id (review 4-accounts-signin #3). A new id there
        // went through Google only to be refused by `adopt`'s unresolved-address guard.
        let id = (try? await AccountManager(store: store).idForNewAccount()) ?? UUID().uuidString
        let isFirst = id == Account.migratedID
        let oauth = await auth.oauth(for: id)
        let api = LiveGmailAPI(tokenProvider: SilentTokenProvider(oauth: oauth), account: id)
        await oauth.setRequestedScopes(AccountServices.requestedScopes(services))
        // Before the browser opens, so the consent page names the user's client. The catch below
        // forgets it with the rest (`AccountAuth.forget` -> `forgetCredentials`).
        if let client { await oauth.setOwnClient(LiveGoogleClientReader.client(client)) }
        do {
            _ = try await oauth.accessToken()   // interactive
            // Gmail unticked on Google's consent screen: say so, before the mailbox check reads the
            // profile and fails with Gmail's 403 instead. The catch below forgets the credentials.
            if AccountManager.refusesGmail(await oauth.lastGrantedScopes()) {
                throw AccountManager.AccountError.gmailAccessNotGranted
            }
            let manager = AccountManager(store: store)
            try await manager.confirmSignedIn(accountID: id, api: api) {
                await oauth.forgetCredentials()
            }
            // Only once the mailbox is confirmed (GRE-383): before that the grant is nobody's. A grant
            // without Gmail throws here, and the catch below leaves no row and no credentials.
            // The Add sheet's switches are the whole choice, and answer the Connect banner.
            try await manager.recordSignIn(accountID: id, granted: await oauth.lastGrantedScopes(),
                                           chosen: services)
        } catch {
            // `confirmSignedIn` forgets the credentials on every failing branch, but `adopt` may
            // already have written the row before a later step threw. Leave nothing half-created.
            // The `try?` silently swallows a failure HERE too (a `removeAccount` that throws), and
            // that is a narrower residual than it looks: `removeAccount` is documented as safe on a
            // missing id, so the only real failure left is something like a locked or corrupt store,
            // in which case there is nothing more this method could do about it anyway. Its failure
            // mode is a stranded row rather than a silent no-op: the credentials are still forgotten
            // on the next line regardless, so the account cannot authenticate, and the row is exactly
            // as recoverable as any other stray row -- removable later from the Accounts pane.
            // The placeholder stays a placeholder: the welcome screen signs in under it.
            if !isFirst { try? await store.removeAccount(id: id) }
            await auth.forget(accountID: id)
            throw error
        }
        return id
    }

    /// Sign in again to an EXISTING account whose Google sign-in expired (founder, 2026-09-29): same
    /// id, same keychain entry, so all of its mail stays and syncing resumes where it stopped.
    ///
    /// The new sign-in is checked BEFORE it is kept: its access token asks Gmail whose mailbox it
    /// opens (`selfAddress`, uncached so a stale answer cannot pass), and `confirmSameMailbox` refuses
    /// a different one, naming both addresses. `GoogleOAuth.reauthorize` stores nothing on that throw,
    /// so a wrong pick in Google's chooser leaves the account exactly as it was.
    func reauthorize(id: String) async throws {
        let oauth = await auth.oauth(for: id)
        let manager = AccountManager(store: store)
        // Gmail plus the services already on, so signing in again never drops one (GRE-383). The
        // grant itself reaches the store through `AccountAuth.observeGrants`, once the check passes.
        await oauth.setRequestedScopes(try await manager.scopesForSignIn(accountID: id))
        try await oauth.reauthorize { accessToken in
            let address = try await LiveGmailAPI(tokenProvider: FixedToken(value: accessToken)).selfAddress()
            try await manager.confirmSameMailbox(accountID: id, signedInAs: address)
        }
    }

    /// Switch services on for an existing account by asking Google for just their scopes, keeping
    /// what it already granted (GRE-383). Google's chooser can still pick another account despite the
    /// hint, so the reply goes through the same mailbox check as `reauthorize`, before anything is kept.
    func connect(id: String, services: Set<GoogleService>) async throws {
        let oauth = await auth.oauth(for: id)
        let manager = AccountManager(store: store)
        guard let address = try await store.account(id: id)?.email else { return }
        let wanted = services.flatMap(AccountServices.scopes(for:))
        try await oauth.grantMore(scopes: wanted, loginHint: address) { accessToken in
            let signedIn = try await LiveGmailAPI(tokenProvider: FixedToken(value: accessToken)).selfAddress()
            try await manager.confirmSameMailbox(accountID: id, signedInAs: signedIn)
        }
        try await manager.recordGrant(accountID: id, granted: await oauth.lastGrantedScopes(),
                                      enabling: services)
    }

    /// Ask Google for the identity scopes on an account that signed in before the app did (GRE-284).
    /// `connect` asks only service scopes, so these are passed explicitly. Same mailbox check as
    /// `connect`, before anything is kept.
    func connectIdentity(id: String) async throws {
        let oauth = await auth.oauth(for: id)
        let manager = AccountManager(store: store)
        guard let address = try await store.account(id: id)?.email else { return }
        try await oauth.grantMore(scopes: AccountServices.identityScopes, loginHint: address) { accessToken in
            let signedIn = try await LiveGmailAPI(tokenProvider: FixedToken(value: accessToken)).selfAddress()
            try await manager.confirmSameMailbox(accountID: id, signedInAs: signedIn)
        }
        try await manager.recordGrant(accountID: id, granted: await oauth.lastGrantedScopes(), enabling: [])
    }

    /// Silent (`LiveFlush`): an expired sign-in opens no browser, and the queue simply stays.
    func sendQueuedChanges(id: String) async {
        _ = await LiveFlush(auth: auth, store: store).flush(only: id)
    }

    func removeAccount(id: String) async throws {
        // Row first, then credentials. The two failure modes are not symmetric: forgetting first and
        // failing to delete leaves an account that looks present and cannot authenticate, while
        // deleting first and failing to forget leaves an orphan Keychain entry that is benign and
        // unreachable, because ids are UUIDs and nothing will ever ask for that key again.
        // Push first (GRE-284): it needs the row and the credentials. It touches the network only
        // when this Mac registered the account, and forgets its push keys either way.
        await push?.remove(accountID: id)
        try await store.removeAccount(id: id)
        await auth.forget(accountID: id)
    }
}

/// A token provider for ONE access token, used once to ask Gmail which mailbox a just-completed
/// sign-in opened, before that sign-in is kept (`reauthorize`, `connect`).
private struct FixedToken: GmailTokenProvider {
    let value: String
    func accessToken() async throws -> String { value }
}
