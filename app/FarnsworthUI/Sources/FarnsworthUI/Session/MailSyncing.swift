import Foundation
import MailStore

/// One account's sync going wrong, reported rather than swallowed (GRE-205).
///
/// **Per-account, because "sync failed" stops being true once there are two.** One account's refresh
/// token expiring must not read as the mailbox being broken — the other account is syncing fine, and
/// telling the user otherwise sends them to fix the wrong thing. It carries the address rather than
/// only the opaque id because an id means nothing to the person reading it.
public struct AccountSyncFailure: Sendable, Equatable {
    /// Nil when the failure is not ABOUT an account — the list of accounts itself could not be read,
    /// so nothing synced and there is no one account to blame.
    public let accountId: String?
    /// Nil only if the account has never resolved its address, which `AccountManager.adopt` makes
    /// unlikely but does not forbid.
    public let email: String?
    public let message: String
    /// The account's Google sign-in has expired: only signing in again fixes it, and the status bar
    /// and Settings offer exactly that (founder, 2026-09-29). Carried through from the foundation's
    /// `AccountFanOut.Failure`, which decides it from the error before it becomes this prose.
    public let needsSignIn: Bool
    /// This Mac could not reach Google (GRE-556), carried through from `AccountFanOut.Failure`, which
    /// decides it from the error (`NoConnection`). Settings > Accounts says Offline for it.
    public let offline: Bool

    /// The `.public` half of the sync log line, summarised from the error itself where it was caught
    /// (`LogSummary`), never from `message` (GRE-580 re-review).
    public let logSummary: String

    public init(accountId: String?, email: String?, message: String, needsSignIn: Bool = false,
                offline: Bool = false, logSummary: String = "error") {
        self.accountId = accountId; self.email = email; self.message = message
        self.needsSignIn = needsSignIn
        self.offline = offline
        self.logSummary = logSummary
    }

    /// What to show a person: the address if we have it, else something honest rather than an id.
    public var accountLabel: String { email ?? "an account" }
}

public protocol MailSyncing: Sendable {
    /// Phase 1 (the newest 2,000 messages) for exactly the accounts named, never "every account that needs one" implicitly (GRE-205).
    /// `SessionModel` passes `store.accountsMissingSyncState()`, which is what makes a newly added
    /// account, a fresh install, and a deleted-and-forgotten account all resolve to the same question
    /// rather than three special cases. `onProgress(done, total)` is called as ingestion proceeds, so
    /// the syncing screen can show a determinate bar on a large mailbox (nil = no reporting).
    ///
    /// **Deliberately no zero-argument overload.** A convenience like `initialSync()` would let a caller
    /// silently mean "all accounts" without saying so, the same trap as a defaulted parameter; see the
    /// deleted one this replaced.
    ///
    /// **Returns the accounts that failed rather than throwing, mirroring `delta()` and
    /// `reconcileLabels()` below (review finding, GRE-205 fix round 1).** A throw here used to abort
    /// the whole call on the FIRST failing account, and `SessionModel` read that as nothing having
    /// synced at all. With two accounts that is false and worse than false: the healthy account's mail
    /// had already landed in the local store, with no coordinator ever built to show it, because
    /// `enterData()` returned out of its catch before reaching that line. One account's problem is not
    /// the whole mailbox's problem, exactly the principle `delta()` already states.
    func initialSync(accounts: [String], onProgress: (@Sendable (Int, Int) -> Void)?) async -> [AccountSyncFailure]
    /// Delta every account, and return the ones that FAILED. Empty means all of them synced.
    ///
    /// Returns rather than throws, and that is the point: with several accounts a throw would abandon
    /// the remaining ones on the first failure, so one expired token would stop the others syncing at
    /// all. Each account is independent and a failure is data, not control flow.
    func delta() async -> [AccountSyncFailure]
    /// Bring the local label table into line with Gmail's (GRE-485), for every account. Separate from
    /// `delta`, which never lists labels, so a label created or deleted in Gmail web reached the app
    /// only by accident: when some message happened to carry it.
    func reconcileLabels() async -> [AccountSyncFailure]
}

/// No-op sync for tests/previews and the default coordinator argument.
public struct NoSync: MailSyncing {
    public init() {}
    public func initialSync(accounts: [String], onProgress: (@Sendable (Int, Int) -> Void)?) async -> [AccountSyncFailure] { [] }
    public func delta() async -> [AccountSyncFailure] { [] }
    public func reconcileLabels() async -> [AccountSyncFailure] { [] }
}
