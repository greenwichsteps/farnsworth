import AppKit

/// Live `AppActivitySource` over AppKit: `.active` when the app is frontmost and not asleep,
/// `.inactive` when running but not frontmost, `.asleep` while the display or system sleeps.
@MainActor
public final class LiveAppActivitySource: AppActivitySource {
    private var asleep = false
    private var handler: (@MainActor () -> Void)?
    private var observers: [NSObjectProtocol] = []

    public init() {
        let nc = NotificationCenter.default
        let wnc = NSWorkspace.shared.notificationCenter
        func obs(_ center: NotificationCenter, _ name: NSNotification.Name, _ body: @escaping @MainActor () -> Void) {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { body() }
            })
        }
        obs(nc, NSApplication.didBecomeActiveNotification) { [weak self] in self?.notify() }
        obs(nc, NSApplication.didResignActiveNotification) { [weak self] in self?.notify() }
        obs(wnc, NSWorkspace.screensDidSleepNotification) { [weak self] in self?.asleep = true; self?.notify() }
        obs(wnc, NSWorkspace.screensDidWakeNotification)  { [weak self] in self?.asleep = false; self?.notify() }
        obs(wnc, NSWorkspace.willSleepNotification)        { [weak self] in self?.asleep = true; self?.notify() }
        obs(wnc, NSWorkspace.didWakeNotification)          { [weak self] in self?.asleep = false; self?.notify() }
    }

    /// Removes the notification observers. Swift 6 rejects touching `observers` (a non-Sendable
    /// `[NSObjectProtocol]`) from a nonisolated `deinit`, so cleanup is an explicit call rather
    /// than automatic teardown; `RootView` calls this from `.onDisappear` alongside
    /// `SyncScheduler.stop()`. A `RootView`-lifetime source that is never explicitly stopped
    /// (e.g. the app quitting) is fine — the process is tearing down anyway.
    public func stop() {
        for o in observers {
            NotificationCenter.default.removeObserver(o)
            NSWorkspace.shared.notificationCenter.removeObserver(o)
        }
        observers.removeAll()
    }

    public func current() -> AppActivity {
        if asleep { return .asleep }
        return NSApplication.shared.isActive ? .active : .inactive
    }
    public func onChange(_ handler: @escaping @MainActor () -> Void) { self.handler = handler }
    private func notify() { handler?() }
}
