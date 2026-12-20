import Foundation
import MailStore

/// The wire shape of a new-mail notification's `userInfo` (GRE-385, GRE-205 bare-id scoping).
///
/// Posting and opening have to agree on the keys without either guessing at the other's shape, which
/// is what this type is for: `LiveNotifications` writes `userInfo(for:)` when it posts, and decodes a
/// tap with `target(from:)`. A message id alone can exist in two accounts, so a notification that
/// cannot say WHICH account it names is one `MailboxCoordinator.openFromNotification` must refuse
/// rather than guess at -- concretely, a notification posted by a build before this one, which never
/// wrote an account into `userInfo` at all. `target(from:)` returns nil for exactly that case, so
/// tapping a stale notification opens nothing instead of possibly opening the wrong account's mail on
/// a colliding id.
public enum NewMailNotification {
    public static let messageKey = "messageID"
    public static let accountKey = "accountID"

    /// GRE-571: a notification whose mail holds a sign-in code gets one action, Copy Code.
    public static let codeCategory = "farnsworth.new-mail.code"
    public static let copyCodeAction = "farnsworth.copy-code"
    /// The code itself, in the notification's userInfo. The banner's own text already shows it (it is in
    /// the subject or snippet), so this adds nothing the Notification Centre did not hold.
    public static let codeKey = "fw.loginCode"
    /// When the coded message arrived, in seconds since 1970 (I3).
    public static let receivedAtKey = "fw.loginCodeReceivedAt"

    /// The userInfo a coded notification adds to `userInfo(for:)`: the code and when its message arrived.
    public static func codeInfo(code: String, receivedAt: Date) -> [String: Any] {
        [codeKey: code, receivedAtKey: receivedAt.timeIntervalSince1970]
    }

    /// The code Copy Code may copy at `now` (I3): only inside the window after the message arrived, the
    /// same `LoginCode.window` every other surface uses. Nil when the window has passed, or when the
    /// notification does not say when its message arrived (fail closed); the caller then opens the
    /// conversation as a tap would.
    public static func copyableCode(userInfo: [AnyHashable: Any], now: Date) -> String? {
        guard let code = userInfo[codeKey] as? String, !code.isEmpty,
              let seconds = (userInfo[receivedAtKey] as? NSNumber)?.doubleValue else { return nil }
        let receivedAt = Date(timeIntervalSince1970: seconds)
        return now < receivedAt.addingTimeInterval(LoginCode.window) ? code : nil
    }

    /// The unified-log record of one posted notification (category `notifications`, `.notice`), so a
    /// live check can read the log instead of screen-capturing the notification area. LOGGED PUBLIC, so
    /// it is built from counts and a yes/no only: never the sender, subject, snippet, address, account
    /// or the code, which all live in the alert beside it.
    public static func logLine(for alert: NewMailAlert) -> String {
        let count = alert.messageCount == 1 ? "1 message" : "\(alert.messageCount) messages"
        return "posted new-mail notification: \(count), Copy Code: \(alert.code == nil ? "no" : "yes")"
    }

    /// What `LiveNotifications` puts in `UNMutableNotificationContent.userInfo` when it posts.
    public static func userInfo(for target: MessageRef) -> [String: String] {
        [messageKey: target.id, accountKey: target.accountId]
    }

    /// The `UNNotificationRequest` identifier. Includes the account, not just the message id: two
    /// accounts can hold the same Gmail id, and a bare-id identifier would let B's arrival silently
    /// replace A's still-unread banner (or vice versa) instead of the two coexisting. The same message
    /// re-arriving under the same account (a re-sync of the same delta) still replaces its own banner
    /// rather than stacking, which is the behaviour this identifier existed for.
    public static func identifier(for target: MessageRef) -> String {
        "\(target.accountId):\(target.id)"
    }

    /// The reverse of `userInfo(for:)`. `nil` unless both keys are present as non-empty strings: a
    /// missing or empty account is treated the same as no account at all, since neither says which
    /// Gmail to read from.
    public static func target(from userInfo: [AnyHashable: Any]) -> MessageRef? {
        guard let id = userInfo[messageKey] as? String, !id.isEmpty,
              let accountId = userInfo[accountKey] as? String, !accountId.isEmpty else { return nil }
        return MessageRef(accountId: accountId, id: id)
    }

    /// The relay's push key, in every push's `userInfo`: which of this Mac's accounts it is about.
    static let pushKeyKey = "k"

    /// What an extension's banner standing for several messages carries: the account, and no message.
    public static func userInfo(forAccount accountId: String) -> [String: String] {
        [accountKey: accountId]
    }

    /// What clicking a banner opens, the app's own or one the notification extension wrote (review
    /// 2026-12-18, 5 #2). Its message when it names one; else its account's Inbox, the account named or, for
    /// the "New mail" placeholder, found by the push key; else just the app. The ids are not checked here:
    /// `MailboxCoordinator.openBanner` does that against this Mac's accounts and mail.
    public static func click(from userInfo: [AnyHashable: Any],
                             accountForPushKey: (String) -> String?) -> BannerClick {
        if let target = target(from: userInfo) { return .message(target) }
        // A message id with no account (a build before GRE-205) names nothing that can be opened safely.
        if let accountId = userInfo[accountKey] as? String, !accountId.isEmpty { return .inbox(accountId: accountId) }
        if let key = userInfo[pushKeyKey] as? String, !key.isEmpty, let accountId = accountForPushKey(key) {
            return .inbox(accountId: accountId)
        }
        return .app
    }
}

/// What a clicked new-mail banner opens.
public enum BannerClick: Equatable, Sendable {
    case message(MessageRef)
    case inbox(accountId: String)
    /// Nothing more than Farnsworth itself.
    case app
}
