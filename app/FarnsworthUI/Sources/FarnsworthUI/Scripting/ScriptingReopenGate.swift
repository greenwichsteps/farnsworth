import Foundation

/// When the app's scripting bridge (GRE-655) asks for the mailbox window while a command waits for it.
///
/// One reopen at a time: once asked, the bridge does not ask again while that reopen is IN FLIGHT, so
/// several commands arriving together open one window. A reopen stops being in flight when a mailbox
/// window is seen (it came up), when a wait ends, or after `inFlightLimit` with nothing to
/// show for it. So a window the user closes again after it came up is reopened by the next request at
/// once (a fixed 30 s throttle made that request time out instead).
///
/// Nothing is asked while a mailbox window is up, shown or in the Dock (one that is up is already on
/// its way to ready, and opening another would make a second one), nor in the
/// first `launchGrace` of a wait while nothing has been built yet (the launch window is still coming).
public struct ScriptingReopenGate: Sendable {
    public let launchGrace: Duration
    public let inFlightLimit: Duration
    private var askedAt: ContinuousClock.Instant?

    public init(launchGrace: Duration, inFlightLimit: Duration) {
        self.launchGrace = launchGrace
        self.inFlightLimit = inFlightLimit
    }

    /// Asked on every poll of a wait. True means: ask for the window now (and it is then in flight).
    public mutating func shouldReopen(hasMailbox: Bool, built: Bool, waitStart: ContinuousClock.Instant,
                                      now: ContinuousClock.Instant) -> Bool {
        if hasMailbox { mailboxSeen(); return false }
        if !built, now - waitStart < launchGrace { return false }
        if let askedAt, now - askedAt < inFlightLimit { return false }
        askedAt = now
        return true
    }

    /// A mailbox window is up: whatever reopen was in flight has arrived.
    public mutating func mailboxSeen() { askedAt = nil }

    /// A wait is over, ready or not: the next request decides afresh.
    public mutating func waitEnded() { askedAt = nil }

    /// Whether a window is the mailbox window and up: on screen, or minimized to the Dock. SwiftUI names
    /// a `WindowGroup(id:)` window "<id>-AppWindow-<n>" and KEEPS a closed one (hidden, its `@State` and
    /// so its `SessionModel` alive: live check 8, 2026-12-03), so neither "a session exists" nor "a
    /// window with this id exists" says a window is up.
    public static func isMailboxWindow(identifier: String?, mailboxID: String, visible: Bool,
                                       minimized: Bool) -> Bool {
        guard let identifier, identifier.hasPrefix(mailboxID + "-") else { return false }
        return visible || minimized
    }
}
