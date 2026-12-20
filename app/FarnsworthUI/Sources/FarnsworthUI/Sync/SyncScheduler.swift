import Foundation

/// A source of the app's foreground/background/sleep state, notifying on change.
/// Implemented by an AppKit adapter (Task 3); faked in tests.
public protocol AppActivitySource: AnyObject {
    @MainActor func current() -> AppActivity
    @MainActor func onChange(_ handler: @escaping @MainActor () -> Void)
}

/// Fires `sync` on an activity-dependent cadence (see `SyncSchedulePolicy`) plus immediately whenever
/// the app becomes active. `sync` = the coordinator's guarded `syncNow`; `sleep` is injected for tests.
///
/// The `Bool` it passes is "is this a catch-up", which decides whether labels are listed (GRE-485).
/// It is TRUE only on becoming active, and that distinction is the whole reason the closure takes an
/// argument: one closure served both triggers, so becoming active inherited the cadence tick's answer
/// and the commonest flow there is stayed broken. Making a label in Gmail web and ⌘-Tabbing back to a
/// running Farnsworth is the exact story GRE-485 is about, and it is a different event from a poll.
@MainActor
public final class SyncScheduler {
    private let source: any AppActivitySource
    private let sync: @MainActor (_ catchingUp: Bool) async -> Void
    private let sleep: @Sendable (Duration) async -> Void
    /// GRE-284 step 3: told `true` when polling stops for sleep and `false` when it resumes, on the
    /// edges only. The heartbeat follows it, so the extension never defers to a scheduler that is not
    /// polling (live 2026-11-30, L4).
    private let asleepChanged: @MainActor (Bool) -> Void
    private var wasAsleep = false
    /// The loop's first wait after a wake: the wake's own sync can fail while Wi-Fi reconnects, and the
    /// extension defers to this app meanwhile, so the retry must not wait a whole interval.
    public static let afterWake: Duration = .seconds(10)
    private var loop: Task<Void, Never>?

    public init(source: any AppActivitySource,
                sync: @escaping @MainActor (_ catchingUp: Bool) async -> Void,
                sleep: @escaping @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) },
                asleepChanged: @escaping @MainActor (Bool) -> Void = { _ in }) {
        self.source = source
        self.sync = sync
        self.sleep = sleep
        self.asleepChanged = asleepChanged
    }

    public func start() {
        source.onChange { [weak self] in self?.activityChanged() }
        wasAsleep = source.current() == .asleep
        if wasAsleep { asleepChanged(true) }
        restart()
    }

    public func stop() {
        loop?.cancel()
        loop = nil
    }

    private func activityChanged() {
        let activity = source.current()
        let asleep = activity == .asleep
        let woke = wasAsleep && !asleep
        if asleep != wasAsleep {
            wasAsleep = asleep
            asleepChanged(asleep)
        }
        if activity == .active || woke {
            // Catching up: the user has just come back from somewhere else, most often the browser,
            // or the Mac has just woken, when mail may have waited the whole sleep (before this, a
            // background wake waited a full 60 s interval first).
            Task { [weak self] in await self?.sync(true) }   // immediate on becoming active or waking
        }
        restart(firstWait: woke ? Self.afterWake : nil)    // re-evaluate the cadence
    }

    /// `firstWait`, when given, replaces the first interval only (`afterWake`).
    private func restart(firstWait: Duration? = nil) {
        loop?.cancel()
        loop = Task { [weak self] in
            var firstWait = firstWait
            while !Task.isCancelled {
                guard let self else { return }
                guard let interval = SyncSchedulePolicy.interval(for: self.source.current()) else {
                    return   // paused (asleep): stop polling; `activityChanged` restarts on the next change
                }
                await self.sleep(firstWait.map { min($0, interval) } ?? interval)
                firstWait = nil
                if Task.isCancelled { return }
                // In a task of its own, so cancelling the LOOP (every activity change restarts it)
                // does not cancel a sync already running. That cancellation reached the delta, which
                // reported it as "Could not sync", and the reloads after it, whose store reads then
                // all failed: an empty sidebar and Inbox, live 2026-10-16. Awaited, so the loop still
                // runs one sync at a time.
                await Task { await self.sync(false) }.value   // a poll, not a catch-up
            }
        }
    }
}
