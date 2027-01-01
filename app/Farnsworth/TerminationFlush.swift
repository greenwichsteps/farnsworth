import AppKit
import FarnsworthUI
import SwiftUI
import os

/// Sends anything still inside its Undo Send window before the app quits (GRE-200, review C1).
///
/// The hold is CLIENT-SIDE: `SendOutbox.flush` skips a held row, and the only thing that sends one
/// promptly is a wake-up task on `MailboxCoordinator`, which dies with the process. So pressing Send
/// and then Cmd-Q inside the window left the message unsent, sitting in Gmail Drafts, with nothing
/// anywhere saying so, until the next launch — on a machine that is not reopened, never. GRE-297
/// exists to make sending survive a quit, and the hold reintroduced exactly that failure for the
/// first few seconds of every send.
///
/// Quitting is read as "I am done waiting", not as an undo. Anyone who wanted it back had the window.
///
/// Also where `mailto:` links arrive (founder, 2026-09-29), because the app has one delegate: they go
/// into `mailto`, which the mailbox window drains once it has an account to send from.
@MainActor
final class TerminationFlush: NSObject, NSApplicationDelegate {
    private static let pushLog = Logger(subsystem: "com.greenwichsteps.farnsworth", category: "push")

    /// Clicks on new-mail banners, held until the mailbox can open them (review 2026-12-18, 5 #2).
    let notificationClicks = NotificationClicks()

    func applicationWillFinishLaunching(_ notification: Notification) {
        notificationClicks.install()
    }

    /// GRE-284: ask macOS for this Mac's push token. The relay registration (a later step) reads it from
    /// `PushToken.shared`.
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApplication.shared.registerForRemoteNotifications()
        // Running from Downloads, the disk image or a translocated copy: offer to move to Applications. Next
        // turn, so the launch finishes first.
        DispatchQueue.main.async { MoveToApplications.offerIfNeeded() }
        // Held sends go out when the Mac sleeps (founder, 2026-12-20), as at quit. An open window's
        // coordinator does this on its own sleep edge and takes its Undo down
        // (`MailboxCoordinator.sendHeldBeforeSleep`); this covers a send held by a window already
        // closed, whose coordinator no longer hears the edge. Two flushes at once are safe (the outbox's
        // atomic claim). Live-verify only, like `outbox` below.
        sleepObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let outbox = self?.outbox else { return }
                Task { _ = await outbox.flushIgnoringHolds() }
            }
        }
    }
    private var sleepObserver: (any NSObjectProtocol)?

    func application(_ application: NSApplication,
                     didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        let first = PushToken.shared.hex == nil
        let changed = PushToken.shared.set(deviceToken)
        // A new token (macOS rotated it) leaves the relay holding the old one: register again. Nil
        // before `build()`, whose own refresh reads the token.
        if changed { onPushTokenChanged?() }
        // First six characters only, once: the whole token is a credential for pushing to this Mac.
        if first, let hex = PushToken.shared.hex {
            Self.pushLog.notice("push token registered \(String(hex.prefix(6)), privacy: .public)")
        }
    }

    func application(_ application: NSApplication,
                     didFailToRegisterForRemoteNotificationsWithError error: any Error) {
        Self.pushLog.error("push registration failed: \(error.localizedDescription, privacy: .public)")
    }

    /// GRE-284: set by `FarnsworthApp.build()` to the push schedule's `refreshNow()`.
    var onPushTokenChanged: (@MainActor () -> Void)?

    /// `mailto:` links not yet opened as a New Message. See `MailtoInbox`.
    let mailto = MailtoInbox()

    /// AppKit's route for a URL opened with this app, a link clicked while it runs or one that launched
    /// it. Handled here rather than by SwiftUI's `onOpenURL`, whose scene-level routing can open a new
    /// mailbox window for a URL; a link wants a compose window, not a mailbox. That SwiftUI hands the
    /// URL to this method instead is on the live-verify list (it cannot be exercised headlessly).
    /// `farnsworth:` links (the subscription's sign-in email and Stripe's return page) go to
    /// `onSubscriptionLink`; anything else to `mailto`, which ignores what is not a `mailto:` link.
    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls {
            if url.scheme?.lowercased() == "farnsworth" {
                if let onSubscriptionLink { onSubscriptionLink(url) } else { heldSubscriptionLinks.append(url) }
            } else {
                mailto.receive(url)
            }
        }
    }

    /// Subscription plan, Task 10: set by `FarnsworthApp.build()` to hand a `farnsworth:` link to the
    /// subscription model. A link that launched the app arrives before `build()`, so links are held until
    /// this is set (at most a few: a person clicks one at a time). A build without our Google client has
    /// no subscription and never sets it; its held links go nowhere.
    var onSubscriptionLink: (@MainActor (URL) -> Void)? {
        didSet {
            guard let onSubscriptionLink else { return }
            let held = heldSubscriptionLinks
            heldSubscriptionLinks = []
            held.forEach(onSubscriptionLink)
        }
    }
    private var heldSubscriptionLinks: [URL] = [] {
        didSet { if heldSubscriptionLinks.count > 4 { heldSubscriptionLinks.removeFirst() } }
    }

    /// Spotlight results clicked (GRE-578), held until the mailbox can open them.
    let spotlight = SpotlightOpenTarget()

    /// AppKit's route for a clicked Spotlight result. Anything that is not one of our results is left
    /// to the system (false).
    func application(_ application: NSApplication, continue userActivity: NSUserActivity,
                     restorationHandler: @escaping ([any NSUserActivityRestoring]) -> Void) -> Bool {
        guard let ref = SpotlightIdentity.ref(activityType: userActivity.activityType,
                                              userInfo: userActivity.userInfo) else { return false }
        spotlight.receive(ref)
        return true
    }

    /// Filled in once the live services are built. Nil before sign-in, when there is nothing queued.
    ///
    /// **This wiring has no test and cannot have one** (the delegate needs a real `NSApplication`),
    /// and deleting the single line in `FarnsworthApp.build()` that sets it leaves every suite green
    /// while quitting silently stops sending held mail. It is on the founder live-verify list for
    /// that reason: send, quit inside the window, check Sent WITHOUT relaunching.
    var outbox: LiveOutbox?
    /// Label changes still queued for Gmail (review 1-sync-store #1), sent at quit beside the outbox
    /// and within the same deadline, best effort: one still inside its backoff window, or one the
    /// deadline cuts off, stays queued for the next launch's first sync. Same wiring caveat as `outbox`.
    var mutations: LiveFlush?
    /// ⌘Q pressed again while a flush is pending re-enters this method. Harmless (concurrent flushes
    /// are safe by the outbox's atomic claim) but it starts a second flush and a second reply, so it
    /// is refused rather than left to AppKit's ordering (review N6).
    private var isTerminating = false

    /// How long quitting may be delayed. A flush is one `drafts.send` per held row against a network
    /// that may be gone, and a quit that hangs is worse than a send that waits for the next launch —
    /// which is exactly where an unflushed row safely lands.
    static let deadline: Duration = .seconds(5)

    /// GRE-284 step 3: filled in by `FarnsworthApp.build()`. Ended once quitting is decided, which
    /// deletes the heartbeat, so the notification extension banners from then on. A crash skips this;
    /// the heartbeat then goes stale within `PushState.appRunningWindow`.
    var pushHandoff: PushHandoff?

    func applicationWillTerminate(_ notification: Notification) {
        pushHandoff?.ended()
        // Queue ids reserved and not used go back, and any ledger change not saved yet (a failed save,
        // a revocation the lock file held up) is saved now (fix round M4, L6).
        outbox?.store.prepareQueueForQuit()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // A compose window's Don't Save may still be reverting its draft behind the closed window
        // (`PendingCloseWork`, review 2026-10-02): it is waited for too, within the same deadline.
        let pending = PendingCloseWork.shared
        // Open compose windows with unsaved work are saved too (review 3-compose-send #7): quitting
        // never asks `windowShouldClose`, so their close prompt never ran and the edits autosave had
        // not written yet were lost without a word. So is a send still under way. `QuitWork` runs all of
        // it and holds the deadline.
        let composing = OpenComposeWindows.shared
        guard outbox != nil || mutations != nil || !pending.isEmpty || composing.needsSaving else { return .terminateNow }
        guard !isTerminating else { return .terminateLater }
        isTerminating = true
        var sendOutbox: (@MainActor @Sendable () async -> Void)?
        if let outbox { sendOutbox = { _ = await outbox.flushIgnoringHolds() } }
        var sendChanges: (@MainActor @Sendable () async -> Void)?
        if let mutations { sendChanges = { _ = await mutations.flush() } }
        Task { @MainActor [sendOutbox, sendChanges] in
            let risk = await QuitWork.run(
                composing: composing, pending: pending,
                sendOutbox: sendOutbox, sendChanges: sendChanges,
                deadline: Self.deadline)
            if !risk.isEmpty, !Self.quitAnyway(risk) {
                isTerminating = false
                sender.reply(toApplicationShouldTerminate: false)
                return
            }
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    /// Asked when an open message could not be sent or saved to Drafts before quitting (offline, Gmail
    /// refused, out of time): the windows stay open with their text on Cancel, and whatever was still
    /// under way goes on.
    private static func quitAnyway(_ risk: QuitRisk) -> Bool {
        let alert = NSAlert()
        alert.messageText = risk.title
        alert.informativeText = risk.message
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Close Anyway")
        return alert.runModal() == .alertSecondButtonReturn
    }
}
