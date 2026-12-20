import Foundation
import MailStore

/// One new message, as a notification would say it (GRE-385).
///
/// A value rather than a `MessageSummary` because the seam should not hand the app target a store
/// type to reinterpret: the decision about what a notification SAYS is made here, once, where it can
/// be tested, and the app target only delivers it.
public struct NewMailAlert: Equatable, Sendable {
    /// Which account this message belongs to (GRE-205 bare-id scoping), so a tap can open it with
    /// `openFromNotification(messageID:accountId:)` instead of guessing on a colliding id.
    public let accountId: String
    /// Opens this conversation when the notification is clicked.
    public let messageID: String
    public let title: String
    public let body: String
    /// GRE-571: a sign-in code found in the subject or snippet, for the Copy Code action. Nil for a summary.
    public let code: String?
    /// When the coded message arrived, so Copy Code can refuse once the code's window has passed (I3).
    public let receivedAt: Date?
    /// How many new messages this one notification stands for: 1, or the burst a summary covers.
    /// Only for the log record (`NewMailNotification.logLine`); the title already says it to the user.
    public let messageCount: Int
    /// Whether this banner plays the new-mail sound. `PacedNotifications` turns it off for every banner
    /// after the first of a burst (founder, 2026-11-25), so a string of banners chimes once.
    public var chimes: Bool

    public init(accountId: String, messageID: String, title: String, body: String, code: String? = nil,
                receivedAt: Date? = nil, messageCount: Int = 1, chimes: Bool = true) {
        self.chimes = chimes
        self.messageCount = messageCount
        self.code = code
        self.receivedAt = receivedAt
        self.accountId = accountId
        self.messageID = messageID
        self.title = title
        self.body = body
    }
}

/// Posting local notifications and setting the dock badge (GRE-385).
///
/// A seam for the usual reason plus one specific to this API: `UNUserNotificationCenter.current()` is
/// a singleton that cannot be constructed, refuses to behave outside a bundled signed app, and asks
/// the user for permission. None of that belongs in a package the test suite drives. `FarnsworthUI`
/// decides WHAT to say and WHEN; the app target's `LiveNotifications` is the only thing that touches
/// `UserNotifications`.
///
/// The badge is here too, though `NSApp.dockTile.badgeLabel` needs no permission and no framework we
/// lack, because a test asserting the number is worth more than saving an indirection.
public protocol Notifying: Sendable {
    /// Post one alert per message. Asks for permission on the first call that has something to say,
    /// in context, rather than at launch (Apple's own guidance).
    func notify(_ alerts: [NewMailAlert]) async
    /// The dock tile's unread count. Zero clears it.
    ///
    /// `@MainActor` and NOT `async`, and both halves matter. It only touches `NSApp.dockTile`, which
    /// is AppKit and has to be on the main actor anyway — but the implementation being `@MainActor`
    /// is not enough, because a call through this PROTOCOL goes through the requirement's isolation,
    /// not the implementation's. As a non-isolated `async` requirement it was a real actor hop out of
    /// and back into the main actor, taken in the middle of `syncNow`, right where a suspension is
    /// most expensive (see `MailboxCoordinator.syncNow`).
    @MainActor
    func setBadge(_ count: Int)
}

/// No-op, for tests, previews, and the default coordinator argument.
public struct NoNotifications: Notifying {
    public init() {}
    public func notify(_ alerts: [NewMailAlert]) async {}
    @MainActor public func setBadge(_ count: Int) {}
}
