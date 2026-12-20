import Foundation
import MailStore

/// Adding and removing an account (GRE-205).
///
/// `FarnsworthUI` links only the `MailStore` product, so the pane cannot run OAuth. Listing and
/// reordering are pure store operations and deliberately do NOT appear here: they stay in the pane's
/// model, where they are testable against a real in-memory store.
public protocol AccountManaging: Sendable {
    /// Runs interactive sign-in, asking Google for Gmail plus `services` (GRE-383), and returns the
    /// id of the account that was added.
    ///
    /// Throws if the user cancels, or if the mailbox they chose is already open as another account.
    /// **On any throw it must leave NO account row behind**: a row with no credentials can only ever
    /// render as broken, and the user has no way to tell it from a real account.
    func addAccount(services: Set<GoogleService>) async throws -> String
    func removeAccount(id: String) async throws
    /// Sends this account's queued label changes to Gmail now, before it is removed (review 2026-12-18,
    /// sync #2): removing it deletes the queue. Whatever does not go stays queued. May take as long as the
    /// network does; the caller bounds the wait.
    func sendQueuedChanges(id: String) async
    /// Signs in again to an EXISTING account whose Google sign-in expired, keeping its id and all of
    /// its mail (founder, 2026-09-29). Throws, changing nothing, if the user cancels or signs in as
    /// a different mailbox.
    func reauthorize(id: String) async throws
    /// Asks Google for `services` on an existing account, keeping what it already granted (GRE-383).
    /// Throws, changing nothing, if the user cancels or picks a different Google account.
    func connect(id: String, services: Set<GoogleService>) async throws
    /// Asks Google for the identity scopes (`AccountServices.identityScopes`) on an existing account
    /// that signed in before the app asked for them, so it can notify while closed (GRE-284). Same
    /// rules as `connect`: throws, changing nothing, on a cancel or a different mailbox.
    func connectIdentity(id: String) async throws

    // MARK: own Google client (`app/own-client-design.md`)

    /// `addAccount(services:)`, through the user's own Google client when `client` is set. Same rule:
    /// on any throw nothing is left behind, the client included.
    func addAccount(services: Set<GoogleService>, client: GoogleClientCredentials?) async throws -> String
    /// Whether the account signs in through its owner's own client rather than ours.
    func usesOwnClient(id: String) async -> Bool
    /// The account's own client, nil when it signs in through ours. The welcome screen fills it in when every
    /// sign-in expired and this account signs in again (`SessionModel.firstWelcome`).
    func ownClient(id: String) async -> GoogleClientCredentials?
    /// Moves an existing account to `client` (its own), or back to ours with nil, by signing in again
    /// through it. Kept only if the sign-in opens the same mailbox; on a throw nothing changes.
    func switchClient(id: String, to client: GoogleClientCredentials?) async throws
    /// Reads and checks a client the user brings, and says whether this build has one of ours.
    var clientReader: any GoogleClientReading { get }
}

public extension AccountManaging {
    /// Fakes that predate own clients add through ours whatever is asked.
    func addAccount(services: Set<GoogleService>, client: GoogleClientCredentials?) async throws -> String {
        try await addAccount(services: services)
    }
    func sendQueuedChanges(id: String) async {}
    func usesOwnClient(id: String) async -> Bool { false }
    func ownClient(id: String) async -> GoogleClientCredentials? { nil }
    func switchClient(id: String, to client: GoogleClientCredentials?) async throws {}
    var clientReader: any GoogleClientReading { NoGoogleClientReading() }
}

/// No-op for tests/previews and the default. `addAccount` returns an empty id rather than throwing,
/// matching the other `No*` conformances in this file's family (e.g. `NoSync`), which report an inert
/// success rather than an error nothing asked for.
public struct NoAccountManagement: AccountManaging {
    public init() {}
    public func addAccount(services: Set<GoogleService>) async throws -> String { "" }
    public func removeAccount(id: String) async throws {}
    public func reauthorize(id: String) async throws {}
    public func connect(id: String, services: Set<GoogleService>) async throws {}
    public func connectIdentity(id: String) async throws {}
}
