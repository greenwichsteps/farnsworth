import Foundation
import GmailAPI
import MailStore

/// Run a sync over every account, and report the ones that failed (GRE-205).
///
/// **This lives here rather than in the app target because the app target has no test bundle.** The
/// rule it carries — one account's failure must never stop the others — is precisely the kind that
/// is invisible until a second account exists and a token expires, and a rule no test can reach is a
/// rule that gets to be wrong. The same reasoning put `AccountManager.confirmSignedIn` here.
///
/// It takes a factory rather than engines, because building one needs `GoogleOAuth` and
/// `LiveGmailAPI`, which belong to the app's wiring, not to the loop.
public struct AccountFanOut: Sendable {
    /// One account's sync going wrong. Mapped to the UI's own type at the seam; this target cannot
    /// see `FarnsworthUI`.
    public struct Failure: Sendable, Equatable {
        /// Nil when the failure is not ABOUT an account — the list of accounts itself could not be
        /// read, so nothing synced and there is no one account to blame.
        public let accountId: String?
        public let email: String?
        /// `error.localizedDescription`. Every error on this path is a `LocalizedError`
        /// (`GmailError`, `OAuthError`, `AccountError`), so this is real prose rather than
        /// "The operation couldn't be completed. (… error 1.)" — worth knowing before it becomes a
        /// UI string, because a plain `struct Error` would produce exactly that.
        public let message: String
        /// The account's Google sign-in has expired and only signing in again will fix it
        /// (`SignInExpired`, founder 2026-09-29). Decided HERE, from the error itself, because
        /// `message` is prose: once an error is a sentence, "sign in again" and "Gmail is
        /// unreachable" cannot be told apart, and the status bar and Settings need to.
        public let needsSignIn: Bool
        /// This Mac could not reach Google (`NoConnection`, GRE-556), decided here from the error for
        /// the same reason as `needsSignIn`: Settings > Accounts says Offline rather than Could not sync.
        public let offline: Bool

        /// The `.public` half of the log line, from the ERROR (`LogSummary`: "HTTP 400 failedPrecondition",
        /// "pagingStalled"), never from `message`, whose prose can quote an address (GRE-580 re-review).
        public let logSummary: String

        public init(accountId: String?, email: String?, message: String, needsSignIn: Bool = false,
                    offline: Bool = false, logSummary: String = "error") {
            self.logSummary = logSummary
            self.accountId = accountId; self.email = email; self.message = message
            self.needsSignIn = needsSignIn
            self.offline = offline
        }

        /// One account's error, judged the one way the fan-out judges it. Public so a caller that keeps
        /// an account's partial answer (a search whose Gmail half failed, GRE-585) reports the failure
        /// exactly as a thrown one would have been.
        public init(account: Account, error: any Error) {
            self.init(accountId: account.id, email: account.email, message: error.localizedDescription,
                      needsSignIn: SignInExpired.matches(error), offline: NoConnection.matches(error),
                      logSummary: LogSummary.failure(error))
        }
    }

    private let accounts: @Sendable () async throws -> [Account]

    public init(store: MailStore) {
        self.accounts = { try await store.accounts() }
    }

    /// The account source as a closure, so a test can make the ENUMERATION fail. A real `MailStore`
    /// will not throw from `accounts()` on demand, and without this the rule below — that failing to
    /// read the account list is reported rather than swallowed — is a claim no test can reach. That
    /// is the shape of defect this whole branch keeps finding, so it gets a seam.
    init(accounts: @escaping @Sendable () async throws -> [Account]) {
        self.accounts = accounts
    }

    /// **Sequential, not concurrent, and deliberately.** SQLite admits one writer, so N concurrent
    /// engines would serialise on the write transaction anyway while holding N sets of fetched
    /// metadata in memory at once — a 200k mailbox is exactly where that stops being free.
    ///
    /// Returns rather than throws: with several accounts a throw abandons the remaining ones at the
    /// first failure, so one expired token would stop every other account syncing. A failure is data
    /// here, not control flow.
    /// `each`, for work that produces something. The flusher reports which changes Gmail refused,
    /// and those have to survive the fan-out rather than be swallowed with the account boundary.
    public func collect<T: Sendable>(
        _ body: @Sendable (Account) async throws -> [T]
    ) async -> (results: [T], failures: [Failure]) {
        await run(body)
    }

    /// **Sequential, not concurrent, and deliberately.** SQLite admits one writer, so N concurrent
    /// engines would serialise on the write transaction anyway while holding N sets of fetched
    /// metadata in memory at once — a 200k mailbox is exactly where that stops being free.
    ///
    /// Returns rather than throws: with several accounts a throw abandons the remaining ones at the
    /// first failure, so one expired token would stop every other account syncing. A failure is data
    /// here, not control flow.
    public func each(_ body: @Sendable (Account) async throws -> Void) async -> [Failure] {
        await run { account -> [Never] in try await body(account); return [] }.failures
    }

    /// The one loop both shapes share. The accumulator is a local in THIS function rather than a
    /// capture inside a `@Sendable` closure, which Swift 6 refuses — the first version delegated
    /// `collect` to `each` and could not compile for exactly that reason.
    private func run<T: Sendable>(
        _ body: @Sendable (Account) async throws -> [T]
    ) async -> (results: [T], failures: [Failure]) {
        // **An enumeration failure is NOT success**, and reporting it as one was this type's own
        // rationale reintroduced a layer down: a `try?` here turns "I could not find out what the
        // accounts are, so nothing ran at all" into an empty failure list, which every caller reads
        // as everything being fine. That is the loudest possible symptom reported as the quietest.
        // No account to blame, so the failure carries none.
        let found: [Account]
        do {
            found = try await accounts()
        } catch {
            return ([], [Failure(accountId: nil, email: nil,
                                 message: "Farnsworth could not read its list of accounts. \(error.localizedDescription)",
                                 logSummary: LogSummary.failure(error))])
        }
        guard !found.isEmpty else { return ([], []) }

        var results: [T] = []
        var failures: [Failure] = []
        for account in found {
            do {
                results.append(contentsOf: try await body(account))
            } catch {
                failures.append(Failure(account: account, error: error))
            }
        }
        return (results, failures)
    }
}
