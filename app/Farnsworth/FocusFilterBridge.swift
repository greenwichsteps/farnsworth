import AppKit
import FarnsworthUI
import os

/// Where the filter reaches the running mailbox. A static instance because an App Intent has no other
/// way in; `FarnsworthApp.build()` sets `session`.
///
/// **No test can reach this** (it needs a real Focus and a real `NSApplication`). The rule it applies,
/// whether overrides survive a change, is `FocusPause.starting(paused:)`, which is tested.
@MainActor final class FocusFilterBridge {
    static let shared = FocusFilterBridge()
    static let logger = Logger(subsystem: "com.greenwichsteps.farnsworth", category: "focus")

    weak var session: SessionModel?
    private var activeObserver: (any NSObjectProtocol)?

    /// Write the pause first, then tell the mailbox if it is up. Before it is, the write alone is
    /// enough: `MailboxCoordinator.start` reads the defaults.
    func apply(paused ids: Set<String>) async {
        let defaults = FocusPauseDefaults.standard
        defaults.save(defaults.load().starting(paused: ids))
        // GRE-284 step 3: the notification extension stays quiet for these accounts too, the app quit
        // or not. The same account ids: `PushAccountRef.accountID` is the app's `Account.id`.
        PushState(store: SharedPushStore()).setPaused(ids)
        // Counts only: account ids and names stay out of the log.
        Self.logger.notice("focus applied paused=\(ids.count, privacy: .public)")
        if case .ready(let coordinator)? = session?.phase { await coordinator.focusChanged() }
    }

    /// What macOS says the Focus filter is now. A Focus can start or end while the app is quit, so
    /// the stored pause is never trusted alone at launch. A failed read keeps the stored pause.
    func refreshFromSystem() async {
        do {
            let current = try await PauseAccountsFocusFilter.current
            await apply(paused: current.pausedIDs)
        } catch {
            Self.logger.error("focus current failed: \(String(describing: error), privacy: .private)")
        }
    }

    /// Once, at launch: read `.current` now and on every activation (cheap insurance after sleep and
    /// wake, which was not probed).
    func startObserving() {
        guard activeObserver == nil else { return }
        activeObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            Task { @MainActor in await FocusFilterBridge.shared.refreshFromSystem() }
        }
        Task { await refreshFromSystem() }
    }
}
