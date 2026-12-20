import AppKit
import Observation
import SwiftUI

/// What macOS lets Farnsworth do with notifications (GRE-586). Read from `UNUserNotificationCenter` by
/// the app target; this package only says it.
public enum NotificationAccess: Equatable, Sendable {
    /// Not read yet.
    case unknown
    /// Never asked: a request will show the system prompt.
    case notAsked
    /// Refused, or turned off in System Settings. Only System Settings can turn it back on.
    case off
    /// Allowed, with what macOS will actually show.
    case on(banners: Bool, sounds: Bool, badge: Bool)
}

/// Reading and asking for notification permission (GRE-586). The same seam as `Notifying`, for the same
/// reason: the system prompt and `UNUserNotificationCenter` belong in the app target, not in a test.
public protocol NotificationPermission: Sendable {
    func access() async -> NotificationAccess
    /// Shows the system prompt if macOS still will. True when notifications are allowed afterwards.
    func request() async -> Bool
}

/// Nothing to ask: tests, previews, and any window the app target did not equip.
public struct NoNotificationPermission: NotificationPermission {
    public init() {}
    public func access() async -> NotificationAccess { .unknown }
    public func request() async -> Bool { false }
}

private struct NotificationPermissionKey: EnvironmentKey {
    static let defaultValue: any NotificationPermission = NoNotificationPermission()
}

public extension EnvironmentValues {
    var notificationPermission: any NotificationPermission {
        get { self[NotificationPermissionKey.self] }
        set { self[NotificationPermissionKey.self] = newValue }
    }
}

/// Settings > Notifications' state, and the rules for when to ask (GRE-586, founder, 2026-11-10).
@MainActor
@Observable
public final class NotificationSettingsModel {
    public private(set) var access: NotificationAccess = .unknown
    private let permission: any NotificationPermission

    public init(permission: any NotificationPermission) { self.permission = permission }

    /// Read again whenever the pane shows or Farnsworth comes back to the front: the user may have
    /// just changed it in System Settings.
    public func refresh() async { access = await permission.access() }

    /// The pane's Turn On button: the system prompt, then what it left.
    public func turnOn() async {
        _ = await permission.request()
        await refresh()
    }

    /// The Alerts line. American spelling, no em-dashes (copy rules).
    public static func alertsLine(_ access: NotificationAccess) -> String {
        switch access {
        case .unknown: return ""
        // Never asked and turned off are one state to the user: nothing arrives (founder, 2026-11-10).
        case .notAsked, .off: return "Off"
        case .on(let banners, let sounds, let badge):
            let parts = [banners ? "Banners" : nil, sounds ? "Sounds" : nil, badge ? "Badge" : nil].compactMap { $0 }
            return parts.isEmpty ? "On, with no banners, sounds or badge." : parts.joined(separator: ", ")
        }
    }

    /// The pane's one button beside the Alerts line.
    public enum Button: Equatable, Sendable {
        /// "Turn On…". `prompt`: macOS has never asked, so the system prompt can turn it on (and
        /// System Settings does not list Farnsworth until then). Otherwise a refused prompt never shows
        /// again, so it opens Farnsworth's page in System Settings.
        case turnOn(prompt: Bool)
        /// "Manage…": Farnsworth's page in System Settings.
        case manage
    }

    public static func button(_ access: NotificationAccess) -> Button? {
        switch access {
        case .unknown: return nil
        case .notAsked: return .turnOn(prompt: true)
        case .off: return .turnOn(prompt: false)
        case .on: return .manage
        }
    }

    /// After an account's setup sheet: ask now, while the user is there, rather than when the first
    /// notification is due (on a locked or unattended Mac nobody answers, and nothing posts). Only for
    /// a newly added account that wants notifications, and only while macOS has never asked.
    public static func asksAfterSetup(purpose: AccountSetupModel.Purpose, setting: NotificationSetting,
                                      access: NotificationAccess) -> Bool {
        purpose == .added && setting != .none && access == .notAsked
    }
    // Notify while closed (GRE-284), on unless switched off. The registrar owns the key; writing it is enough, since
    // `PushRefreshSchedule` notices a change and refreshes.
    // Each account is its own group headed by its address (founder, 2026-11-30): the picker says what it
    // controls, and the closed switch, under it, reads as part of it.
    static let bannersTitle = "New mail banners"
    /// Under the picker, what its choices mean.
    static let bannersDetail = "Inbox only: new mail in the Inbox. All Mail: new mail anywhere but Spam and Trash."
    static let notifyWhileClosedTitle = "Also while closed"
    static let signInLine = "Sign in again to notify while closed"
    /// An account on its own Google client (`app/own-client-design.md`): the relay trusts only ours.
    static let ownClientLine = "Not available when this account signs in through your personal Google Cloud project. Banners still show while Farnsworth is open."
    /// Closed-app notifications need a trial or a subscription once the relay enforces it (subscription plan).
    static let noEntitlementLine = "Needs a trial or a subscription. Banners still show while Farnsworth is open."
    /// Banners off means push is not registered for the account, so the closed switch would do nothing.
    static func closedSwitchEnabled(_ setting: NotificationSetting) -> Bool { setting != .none }
    static func notifyWhileClosed(_ accountID: String, defaults: UserDefaults = .standard) -> Bool {
        PushRegistrar.isEnabled(accountID, defaults: defaults)
    }
    static func setNotifyWhileClosed(_ on: Bool, for accountID: String, defaults: UserDefaults = .standard) {
        defaults.set(on, forKey: PushRegistrar.enabledKey(accountID))
    }
    /// An account that signed in before the app asked for the identity scopes cannot prove itself to the relay.
    static func needsIdentitySignIn(grantsIdentity: Bool) -> Bool { !grantsIdentity }

    /// What a sign-in row shows beside its button. `.waiting` (this row's browser wait: show Cancel),
    /// `.otherBusy` (another sign-in holds the shared task: the button is disabled), `.idle`.
    enum SignInRow: Equatable { case idle, waiting, otherBusy }
    static func signInRow(rowID: String, signingInAgain: String?) -> SignInRow {
        guard let busy = signingInAgain else { return .idle }
        return busy == rowID ? .waiting : .otherBusy
    }
    /// The accounts model's error is model-wide and does not say which account failed, so the pane shows
    /// it once, under the Accounts section, not under a row. Empty text is no error.
    static func signInError(_ message: String?) -> String? {
        guard let message, !message.isEmpty else { return nil }
        return message
    }


    /// Farnsworth's page in System Settings > Notifications.
    public static let systemSettingsURL =
        URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=com.greenwichsteps.farnsworth")!

    public func openSystemSettings() { NSWorkspace.shared.open(Self.systemSettingsURL) }
}
