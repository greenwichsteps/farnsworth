import FarnsworthUI
import GmailAPI
import GmailSync
import MailStore
import os

/// The app's `MailSyncing`: **one `SyncEngine` per account, over the shared store** (GRE-205).
///
/// The fan-out lives here rather than in the coordinator because this is the layer that can build an
/// engine at all — an engine needs that account's own `LiveGmailAPI`, which needs that account's own
/// `GoogleOAuth`, which is what `AccountAuth` vends. `FarnsworthUI` links only `MailStore` and cannot
/// name any of those types.
///
/// Engines are NOT cached. One is built per sync, which costs an allocation and nothing else: the
/// expensive parts (the token, and the identity that owns it) live in `AccountAuth`, which does cache
/// and must, because two providers for one account mean two live access tokens.
struct LiveSync: MailSyncing {
    let auth: AccountAuth
    let store: MailStore

    private func engine(for accountId: String) async -> SyncEngine {
        let oauth = await auth.oauth(for: accountId)
        let api = LiveGmailAPI(tokenProvider: SilentTokenProvider(oauth: oauth), account: accountId)
        return SyncEngine(api: api, store: store, accountId: accountId)
    }

    /// Phase 1 for exactly the accounts named, each through its own engine (GRE-205). `SessionModel`
    /// supplies `store.accountsMissingSyncState()`, so this runs sequentially over whatever that set
    /// is: one account on a fresh install or a first sign-in, several when more than one account has
    /// never synced.
    ///
    /// **Continues past a failing account and returns which ones failed, rather than aborting the
    /// whole call** (review finding, GRE-205 fix round 1): the same principle `delta()` and
    /// `reconcileLabels()` already follow, one account's failure is data, not control flow. Aborting
    /// used to mean that a SECOND account's expired token stopped the FIRST account's mail from ever
    /// reaching a coordinator at all, even though it had already landed safely in the local store.
    /// Every per-account sync failure is logged here, where the error still has its full text. The
    /// status line names only the account and the Accounts pane may not be showing it, so without this
    /// a failing sync is undiagnosable from outside the app (founder, 2026-09-25: a second account's
    /// first full sync failed on the same chunk every tick, and nothing anywhere said why). The status
    /// and reason codes are `.public` (the unified log would otherwise redact the only part worth
    /// reading); the error's prose is `.private`, since it can quote an address (GRE-580 review I1). Read with
    /// `log show --last 1h --predicate 'subsystem == "com.greenwichsteps.farnsworth" AND category == "sync"'`.
    static let log = Logger(subsystem: "com.greenwichsteps.farnsworth", category: "sync")

    private static func record(_ failures: [AccountSyncFailure], _ what: String) -> [AccountSyncFailure] {
        for f in failures {
            // The summary was made from the error itself where it was caught (status, reason, case name);
            // the message is localized prose that can quote an address, so it stays private (GRE-580).
            log.error("\(what, privacy: .public) failed for \(f.accountId ?? "<account list>", privacy: .public): \(f.logSummary, privacy: .public); \(f.message, privacy: .private)")
        }
        return failures
    }

    func initialSync(accounts: [String], onProgress: (@Sendable (Int, Int) -> Void)?) async -> [AccountSyncFailure] {
        var failures: [AccountSyncFailure] = []
        for accountId in accounts {
            do {
                try await engine(for: accountId).initialSync(onProgress: onProgress)
            } catch {
                // Best-effort: an account's address is unlikely to be known yet during a FIRST sync
                // (that round trip runs later, once the session is `.ready`), so this is nil-tolerant
                // rather than a second failure mode.
                let email = ((try? await store.account(id: accountId)) ?? nil)?.email
                failures.append(AccountSyncFailure(accountId: accountId, email: email,
                                                    message: error.localizedDescription,
                                                    needsSignIn: SignInExpired.matches(error),
                                                    offline: NoConnection.matches(error),
                                                    logSummary: LogSummary.failure(error)))
            }
        }
        return Self.record(failures, "first sync")
    }

    /// Per account: Phase 1 if it has never had one, else a delta.
    ///
    /// This is the same set `SessionModel` asks about at launch, asked again on every tick, which is
    /// how an account added from Settings gets its first sync without a code path of its own. A newly
    /// added 200k mailbox therefore gets its Phase 1 (seconds, not hours) inside an ordinary poll tick;
    /// progress is reported as per-account state in the Accounts pane rather than by dropping a
    /// `.ready` session back to the syncing splash.
    func delta() async -> [AccountSyncFailure] {
        let missing = Set((try? await store.accountsMissingSyncState()) ?? [])
        return Self.record(await eachAccount { engine, accountId in
            if missing.contains(accountId) { try await engine.initialSync(onProgress: nil) }
            else { try await engine.incrementalDelta() }
        }, "delta")
    }

    func reconcileLabels() async -> [AccountSyncFailure] {
        Self.record(await eachAccount { engine, _ in try await engine.reconcileLabels() }, "label reconcile")
    }

    /// The loop itself is `AccountFanOut`, in GmailSync, so the rule it carries — one account's
    /// failure never stops the others — is reachable by a test. This maps its report to the UI's
    /// type, and hands the account id alongside the engine so a caller (namely `delta()`) can decide
    /// full-versus-delta per account.
    private func eachAccount(
        _ body: @escaping @Sendable (SyncEngine, String) async throws -> Void
    ) async -> [AccountSyncFailure] {
        let auth = self.auth, store = self.store
        return await AccountFanOut(store: store).each { account in
            let oauth = await auth.oauth(for: account.id)
            let api = LiveGmailAPI(tokenProvider: SilentTokenProvider(oauth: oauth), account: account.id)
            try await body(SyncEngine(api: api, store: store, accountId: account.id), account.id)
        }.map(AccountSyncFailure.init)
    }
}

extension AccountSyncFailure {
    /// The fan-out's report as the UI's type, every field carried (GRE-556). The one crossing for
    /// every fan-out (sync, flush, outbox, search), so a field the foundation decides from the error
    /// (`needsSignIn`, `offline`) cannot be dropped at one seam and kept at another.
    init(_ failure: AccountFanOut.Failure) {
        self.init(accountId: failure.accountId, email: failure.email, message: failure.message,
                  needsSignIn: failure.needsSignIn, offline: failure.offline, logSummary: failure.logSummary)
    }
}
