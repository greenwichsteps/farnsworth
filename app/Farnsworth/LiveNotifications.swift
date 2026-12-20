import AppKit
import FarnsworthUI
import MailStore
import os
import UserNotifications

/// New-message notifications and the dock badge (GRE-385, while-open half).
///
/// With `NotificationClicks` below, the only thing in the app that touches `UserNotifications`. `FarnsworthUI` decides what to say and
/// when; this delivers it. See `Notifying` for why that split exists.
final class LiveNotifications: Notifying {
    /// Asked for on the first call with something to say, NOT at launch. Apple's guidance is to ask
    /// in context, and "mail just arrived" is the context. A refusal is remembered by the system, so
    /// a later call simply posts nothing rather than asking again.
    ///
    /// `.badge` is requested even though the DOCK tile badge below needs no permission: it is the
    /// notification badge that is covered here, and asking for all three at once avoids a second
    /// prompt if this ever grows a badge on the notification itself.
    func notify(_ alerts: [NewMailAlert]) async {
        guard !alerts.isEmpty else { return }
        guard (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .badge, .sound])) == true else {
            // Without this line a Mac where notifications were never allowed posts nothing and says
            // nothing (live, Mac mini, 2026-11-10).
            Self.log.notice("new-mail notification not posted: notifications are not allowed (\(alerts.count, privacy: .public) alerts)")
            return
        }
        for alert in alerts {
            let content = UNMutableNotificationContent()
            content.title = alert.title
            content.body = alert.body
            // Silent past a burst's first banner (`PacedNotifications`, founder 2026-11-25).
            content.sound = alert.chimes
                ? NewMailSound.choice(UserDefaults.standard.string(forKey: NewMailSound.storageKey)).notificationSound
                : nil
            let ref = MessageRef(accountId: alert.accountId, id: alert.messageID)
            content.userInfo = NewMailNotification.userInfo(for: ref)
            if let code = alert.code, let receivedAt = alert.receivedAt {
                content.categoryIdentifier = NewMailNotification.codeCategory
                for (key, value) in NewMailNotification.codeInfo(code: code, receivedAt: receivedAt) {
                    content.userInfo[key] = value
                }
            }
            // A nil trigger delivers immediately. The identifier carries the account (GRE-205 bare-id
            // scoping): the same message arriving twice under the same account (a re-sync of the same
            // delta) still replaces rather than stacks, but two accounts' colliding ids no longer
            // replace each other's banner.
            let request = UNNotificationRequest(identifier: NewMailNotification.identifier(for: ref), content: content, trigger: nil)
            // One public line per posted notification (`NewMailNotification.logLine`: counts and a
            // yes/no only), so a live check can read the log rather than the screen.
            do {
                try await UNUserNotificationCenter.current().add(request)
                Self.log.notice("\(NewMailNotification.logLine(for: alert), privacy: .public)")
            } catch {
                Self.log.error("could not post a new-mail notification (\(alert.messageCount, privacy: .public) messages)")
            }
        }
    }

    private static let log = Logger(subsystem: "com.greenwichsteps.farnsworth", category: "notifications")

    /// `NSApp.dockTile.badgeLabel`, which is not a notification and needs no authorization at all.
    /// Nil rather than "0": a zero badge draws a red circle with a zero in it.
    ///
    /// The explicit `display()` is not decoration. Setting `badgeLabel` on an app that is not active
    /// does not reliably redraw the tile, which showed up as a badge that only appeared once the
    /// founder clicked the Dock icon (2026-09-22).
    @MainActor
    func setBadge(_ count: Int) {
        NSApp.dockTile.badgeLabel = count > 0 ? String(count) : nil
        NSApp.dockTile.display()
    }
}

/// What happens when a notification is clicked, or arrives with Farnsworth frontmost.
///
/// One per process, owned by the app delegate and installed before launch finishes: macOS hands a click
/// that LAUNCHED the app only to a delegate already in place by then, and the delegate property is weak, so
/// one owned by the mailbox window's session (as this was) died with the window and clicks went nowhere
/// (review 2026-12-18, 5 #2).
///
/// **No test can reach this** (it needs a real click). What a click names is `NewMailNotification.click`, and
/// holding and opening it are `BannerClicks` and `MailboxCoordinator.openBanner`, which are tested.
final class NotificationClicks: NSObject, UNUserNotificationCenterDelegate, Sendable {
    @MainActor private let clicks = BannerClicks(ready: { ScriptingBridge.shared.coordinator },
                                                 openMailbox: { await ScriptingBridge.shared.bringUpMailbox() })

    @MainActor
    func install() {
        UNUserNotificationCenter.current().delegate = self
        let copy = UNNotificationAction(identifier: NewMailNotification.copyCodeAction, title: "Copy Code", options: [])
        UNUserNotificationCenter.current().setNotificationCategories([
            UNNotificationCategory(identifier: NewMailNotification.codeCategory, actions: [copy], intentIdentifiers: [])
        ])
    }

    /// The mailbox became ready: a click still held opens now.
    @MainActor func flush() { clicks.flush() }

    /// A tap opens the conversation, for the app's own banners and the extension's alike. Without this a
    /// notification is only noise.
    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                didReceive response: UNNotificationResponse) async {
        // Copy Code copies without opening the app, but only inside the code's window (I3): an expired
        // code is not copied, and the click opens the conversation as a tap would.
        if response.actionIdentifier == NewMailNotification.copyCodeAction,
           let code = NewMailNotification.copyableCode(userInfo: response.notification.request.content.userInfo,
                                                       now: Date()) {
            await MainActor.run { LoginCodeActions.copy(code) }
            return
        }
        let state = PushState(store: SharedPushStore())
        let click = NewMailNotification.click(from: response.notification.request.content.userInfo,
                                              accountForPushKey: { state.ref(pushKey: $0)?.accountID })
        await MainActor.run {
            NSApp.activate(ignoringOtherApps: true)
            ScriptingBridge.shared.raiseMailbox()
            clicks.receive(click)
        }
    }

    /// Nothing is presented while Farnsworth is frontmost. Mail arriving while you are looking at the app
    /// still updates the badge and the list; interrupting you about something already on screen is the
    /// noise that makes people turn notifications off (founder decision 2026-09-22).
    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        []
    }
}

/// GRE-586: the permission behind Settings > Notifications and the Account Added sheet's ask.
struct LiveNotificationPermission: NotificationPermission {
    func access() async -> NotificationAccess {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        switch settings.authorizationStatus {
        case .notDetermined: return .notAsked
        case .denied: return .off
        case .authorized, .provisional, .ephemeral:
            return .on(banners: settings.alertSetting == .enabled,
                       sounds: settings.soundSetting == .enabled,
                       badge: settings.badgeSetting == .enabled)
        @unknown default: return .unknown
        }
    }

    func request() async -> Bool {
        (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .badge, .sound])) == true
    }
}
