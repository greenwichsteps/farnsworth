import FarnsworthUI
import GmailAPI
import GmailSync
import MailStore

/// The app's live implementation of FarnsworthUI's MutationFlushing: drains the
/// pending_mutation queue to Gmail.
///
/// A RETRYABLE failure (network, 429, 5xx) is swallowed here: the optimistic local change persists,
/// the mutation stays queued, and the flusher backs off before trying again. A PERMANENT rejection is
/// not swallowed any more (GRE-415) -- the flusher has reverted the local change, and what it refused
/// is mapped across the seam so the coordinator can tell the user which action came back. `try?`
/// still covers a thrown flush, which now means a store write failed rather than Gmail refusing
/// anything.
///
/// NOTE: as of GRE-181 the app constructs this with a silent-token-backed api
/// (SilentTokenProvider over GoogleOAuth.accessTokenSilent, see FarnsworthApp), so on
/// refresh-token expiry a flush is a silent no-op (the mutation stays queued), never an
/// INTERACTIVE browser sign-in. The only interactive path is the explicit "Sign in" button.
struct LiveFlush: MutationFlushing {
    let auth: AccountAuth
    let store: MailStore

    /// **Per account, because the queue and the credentials must agree** (GRE-205). Unscoped, this
    /// drained every account's pending triage through ONE account's Gmail: an archive performed in
    /// mailbox B applied to mailbox A, silently and on the wire. One flusher per account, each
    /// reading only its own queue.
    ///
    /// A failing account does not stop the others, and the rejections still cross the seam because
    /// the coordinator tells the user which action Gmail refused.
    ///
    /// **The fan-out's own failure list now crosses the seam too (GRE-205, task 11).** It used to be
    /// discarded here because `MutationFlushing.flush()` had no channel for it; `FlushOutcome.failures`
    /// is that channel, wired to `MailboxCoordinator.syncFailures` the same way `LiveSync`'s already
    /// are. Before this, if `store.accounts()` itself threw, NOTHING flushed and nobody was told: the
    /// loudest symptom reported as the quietest, which is the thing `AccountFanOut` exists to avoid.
    func flush() async -> FlushOutcome { await flush(only: nil) }

    /// One account's queue, or every account's with nil.
    func flush(only accountId: String?) async -> FlushOutcome {
        let auth = self.auth, store = self.store
        return await Self.serial.run { await Self.drain(auth: auth, store: store, only: accountId) }
    }

    /// One flush at a time in the whole process, in the order asked (review 1-sync-store #1). Each
    /// mailbox window's coordinator chains its own flushes (`flushSerialized`), but the quit flush in
    /// `TerminationFlush` and a second window's coordinator are outside that chain, and two flushes
    /// that overlap can re-send an entry the other has sent but not yet deleted, after the opposite
    /// change: the reorder `flushSerialized` exists to prevent.
    private static let serial = SerialFlushes()

    private actor SerialFlushes {
        private var last: Task<FlushOutcome, Never>?
        /// The new task is recorded before any suspension, so calls run in the order they arrived.
        func run(_ work: @escaping @Sendable () async -> FlushOutcome) async -> FlushOutcome {
            let prior = last
            let mine = Task { _ = await prior?.value; return await work() }
            last = mine
            return await mine.value
        }
    }

    private static func drain(auth: AccountAuth, store: MailStore, only: String?) async -> FlushOutcome {
        // Each rejection is stamped with the account whose queue it came from, inside the fan-out
        // where that is still known: the status line names the label, and a label id is only
        // meaningful within one account (`Label_3` is a different label in each).
        let (reverted, failures) = await AccountFanOut(store: store).collect { account -> [RevertedChange] in
            guard only == nil || account.id == only else { return [] }
            let oauth = await auth.oauth(for: account.id)
            let api = LiveGmailAPI(tokenProvider: SilentTokenProvider(oauth: oauth), account: account.id)
            return try await MutationFlusher(api: api, store: store, accountId: account.id).flush()
                .map { RevertedChange(kind: Self.kind($0.kind), added: $0.addedLabelIDs,
                                      removed: $0.removedLabelIDs, accountId: account.id) }
        }
        return FlushOutcome(
            reverted: reverted,
            failures: failures.map(AccountSyncFailure.init))
    }

    /// The two enums are deliberately separate types rather than one shared one: `RejectedMutation`
    /// lives in GmailSync, which FarnsworthUI does not link. Spelled out case by case so adding a
    /// queue operation fails to compile here instead of quietly arriving as a label change.
    private static func kind(_ k: RejectedMutation.Kind) -> RevertedChange.Kind {
        switch k {
        case .labels: .labels
        case .trash: .trash
        case .untrash: .untrash
        }
    }
}
