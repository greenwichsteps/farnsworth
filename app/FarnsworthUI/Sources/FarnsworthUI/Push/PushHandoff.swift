import Foundation

/// What the running app and the notification extension tell each other (GRE-284 step 3). The
/// heartbeat: "a mailbox session is syncing and will banner" (ruling R3), written on every sync tick
/// and deleted when that sync stops or the app quits, so the extension stays quiet only while the app
/// would banner itself. The cursors: each account's Gmail history id as the app syncs past it, so
/// quitting does not make the next push banner what the app already announced. And, the other way, the
/// message ids the extension bannered, so mail bannered just before launch is not announced twice.
///
/// Closures, so the coordinator never sees the keychain and every test and preview gets `.none`.
public struct PushHandoff: Sendable {
    /// Account id to that account's stored Gmail history id, after a sync.
    public let synced: @Sendable ([String: String]) -> Void
    /// The message ids the extension bannered for this account.
    public let bannered: @Sendable (String) -> Set<String>
    /// A sync tick of a mailbox session, at this time: the heartbeat.
    public let alive: @Sendable (Date) -> Void
    /// That session's sync stopped (its window closed) or the app is quitting: no heartbeat.
    public let ended: @Sendable () -> Void
    /// This window signed an account in, or changed what its registration carries, so the push schedule
    /// should refresh now (review 2026-12-18, 5 #1). Settings has its own handlers for the same.
    public let accountsChanged: @Sendable () -> Void

    public init(synced: @escaping @Sendable ([String: String]) -> Void,
                bannered: @escaping @Sendable (String) -> Set<String>,
                alive: @escaping @Sendable (Date) -> Void = { _ in },
                ended: @escaping @Sendable () -> Void = {},
                accountsChanged: @escaping @Sendable () -> Void = {}) {
        self.synced = synced; self.bannered = bannered; self.alive = alive; self.ended = ended
        self.accountsChanged = accountsChanged
    }

    /// Hands nothing over, finds nothing bannered, and writes no heartbeat.
    public static let none = PushHandoff(synced: { _ in }, bannered: { _ in [] })

    /// Through the shared keychain. A cursor is written only for an account the extension knows (it has
    /// a ref): one for any other account would never be read, and nothing would ever delete it, since
    /// `removeRef` runs only for a registered account. Forward only, through `setCursor`.
    public static func live(state: PushState, accountsChanged: @escaping @Sendable () -> Void = {}) -> PushHandoff {
        PushHandoff(
            synced: { cursors in
                for (accountID, historyId) in cursors where state.ref(accountID: accountID) != nil {
                    state.setCursor(historyId, accountID: accountID)
                }
            },
            bannered: { Set(state.bannered(accountID: $0)) },
            alive: { state.setAppRunning(at: $0) },
            ended: { state.clearAppRunning() },
            accountsChanged: accountsChanged)
    }
}
