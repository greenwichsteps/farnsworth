import Foundation
import Contacts
import os
import MailStore

/// Refreshes each account's Google contacts at launch and every six hours, and keeps the photos the
/// views draw in step (GRE-381).
///
/// **Owned by a view `.task`** (`RootView`), as `BackfillLoop` is: cancelling that task ends `run()`,
/// so a closed window stops spending People API quota.
///
/// A refresh failure is logged and retried 15 minutes later, never shown: contacts are a nicety on
/// top of mail, and the mail's own status line already says when an account cannot reach Google.
@MainActor
public final class ContactsLoop {
    /// The shortest sleep: a due time already passed must not spin.
    static let minimumWait: TimeInterval = 60
    static let log = Logger(subsystem: "com.greenwichsteps.farnsworth", category: "contacts")

    private let store: MailStore
    private let refresher: any ContactsRefreshing
    private let photos: ContactPhotos?
    private let interval: TimeInterval
    private let retryAfterFailure: TimeInterval
    private let sleep: (TimeInterval) async throws -> Void
    private let now: () -> Date
    private let signInExpired: (String) -> Bool
    private let macEnabled: () -> Bool
    private let center: NotificationCenter
    private let macDebounce: TimeInterval
    private let holdsContactStore: Bool
    /// When each account was last TRIED this session. A failed refresh stamps nothing in the store, so
    /// without this an account whose refresh keeps failing would be due again after a minute.
    private var attempted: [String: Date] = [:]
    /// Accounts whose last attempt failed: due `retryAfterFailure` after it, not `interval`.
    private var failed: Set<String> = []
    /// Accounts with a refresh running, so the cycle and a Contacts switch never run two at once.
    private var refreshing: Set<String> = []
    private var pendingMacReload: Task<Void, Never>?
    /// The sleep in progress, so `wake()` can end it early.
    private var sleeping: Task<Void, Error>?
    /// A wake that arrived while a cycle was running: the loop runs another cycle straight after,
    /// rather than a second one alongside.
    private var wakeRequested = false

    public init(store: MailStore, refresher: any ContactsRefreshing, photos: ContactPhotos?,
                interval: TimeInterval = 6 * 3600,
                retryAfterFailure: TimeInterval = 15 * 60,
                sleep: @escaping (TimeInterval) async throws -> Void = {
                    try await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000))
                },
                now: @escaping () -> Date = Date.init,
                signInExpired: @escaping (String) -> Bool = { _ in false },
                macEnabled: @escaping () -> Bool = { MacContactsSetting.isEnabled() },
                center: NotificationCenter = .default,
                macDebounce: TimeInterval = 2,
                holdsContactStore: Bool = true) {
        self.store = store; self.refresher = refresher; self.photos = photos
        self.interval = interval; self.retryAfterFailure = retryAfterFailure
        self.sleep = sleep; self.now = now
        self.signInExpired = signInExpired; self.macEnabled = macEnabled
        self.center = center; self.macDebounce = macDebounce
        self.holdsContactStore = holdsContactStore
    }

    /// First loads the photos from what the store already holds, so a launch shows them without
    /// waiting on Google. Then, each cycle: refresh every usable account whose last refresh (the
    /// oldest of its sources' `refreshedAt`) is older than `interval` or missing, or whose last
    /// attempt failed `retryAfterFailure` ago; reload the photos if any refresh succeeded or the
    /// usable accounts are no longer those the photos were built from (an account removed, a grant
    /// lost); sleep until the next account is due (at least a minute, at most `interval`). Meanwhile
    /// the Mac's Contacts changing, or the "Contacts on this Mac" switch, reloads the photos. Returns
    /// when the calling task is cancelled.
    public func run() async {
        let observers = observeMacChanges()
        // Contacts posts `CNContactStoreDidChange` to a process holding a store; the reader's own
        // stores live only for one read. Off in tests, where a store only logs that contactsd is
        // out of reach.
        let liveStore = holdsContactStore ? CNContactStore() : nil
        defer {
            observers.forEach { center.removeObserver($0) }
            pendingMacReload?.cancel()
            withExtendedLifetime(liveStore) {}
        }
        await photos?.reload()
        while !Task.isCancelled {
            wakeRequested = false
            let (refreshedAny, usable, wait) = await cycle()
            if Task.isCancelled { return }
            if let photos, refreshedAny || (usable != nil && photos.builtAccounts != usable) {
                await photos.reload()
            }
            if wakeRequested { continue }
            // The sleep runs in its own task so `wake()` can cancel it without cancelling the loop.
            let sleep = self.sleep
            let nap = Task { try await sleep(wait) }
            sleeping = nap
            let slept = await withTaskCancellationHandler { await nap.result } onCancel: { nap.cancel() }
            sleeping = nil
            if Task.isCancelled { return }
            if case .failure = slept, !wakeRequested { return }
        }
    }

    /// Run a cycle now rather than at the next due time: an account was added, or signed in again.
    /// Ends the current sleep; during a cycle, another follows it at once (never two together).
    /// Forgets failed attempts too, since what made them fail may be what just changed. The cycle
    /// also reloads the photos when the usable accounts changed (an account removed).
    public func wake() {
        wakeRequested = true
        attempted.removeAll()
        failed.removeAll()
        sleeping?.cancel()
    }

    /// The Contacts switch changed in Settings. On: refresh that account now (unless its sign-in
    /// expired), so its photos appear without waiting for the next cycle. Off: the store already dropped its contacts; reload so its
    /// photos go too.
    public func contactsSwitched(accountId: String, on: Bool) async {
        if on, !signInExpired(accountId), await refresh(accountId) == .cancelled { return }
        await photos?.reload()
    }

    private enum Outcome { case refreshed, failed, skipped, cancelled }

    /// One pass over the accounts. Returns whether any refresh succeeded, the accounts with usable
    /// Contacts (nil when the store could not say, so the photos are left alone), and how long to sleep.
    private func cycle() async -> (Bool, Set<String>?, TimeInterval) {
        let read = try? await store.accounts()
        let usableAccounts = (read ?? []).filter { AccountServices.isUsable(.contacts, account: $0) }
        let usable = read.map { _ in Set(usableAccounts.map(\.id)) }
        var refreshedAny = false
        var nextDue: Date?
        for account in usableAccounts {
            if Task.isCancelled { break }
            let id = account.id
            // Signing in again is the user's to do; until then every call would fail the same way.
            if signInExpired(id) { continue }
            let stored = (try? await store.contactsRefreshedAt(accountId: id)) ?? nil
            let due = dueDate(id, stored: stored)
            if now() < due {
                nextDue = min(nextDue ?? .distantFuture, due)
                continue
            }
            switch await refresh(id) {
            case .cancelled: return (refreshedAny, usable, interval)
            case .refreshed: refreshedAny = true
            case .failed, .skipped: break
            }
            nextDue = min(nextDue ?? .distantFuture, dueDate(id, stored: nil))
        }
        let wait = nextDue.map { $0.timeIntervalSince(now()) } ?? interval
        return (refreshedAny, usable, min(max(wait, Self.minimumWait), interval))
    }

    /// The later of: `interval` after the stored stamp, and the wait after this session's last
    /// attempt (`retryAfterFailure` when it failed, else `interval`). Never stamped nor tried: now.
    private func dueDate(_ id: String, stored: Date?) -> Date {
        var due = stored.map { $0.addingTimeInterval(interval) } ?? .distantPast
        if let tried = attempted[id] {
            due = max(due, tried.addingTimeInterval(failed.contains(id) ? retryAfterFailure : interval))
        }
        return due
    }

    private func refresh(_ id: String) async -> Outcome {
        guard !refreshing.contains(id) else { return .skipped }
        refreshing.insert(id)
        defer { refreshing.remove(id) }
        attempted[id] = now()
        do {
            try await refresher.refresh(accountId: id)
            failed.remove(id)
            return .refreshed
        } catch is CancellationError {
            return .cancelled
        } catch {
            failed.insert(id)
            Self.log.error("contacts refresh failed for \(id, privacy: .public): \(String(describing: error), privacy: .private)")
            return .failed
        }
    }

    /// The Mac's Contacts changed (only while Mac contacts are on), or the switch itself changed
    /// (either way). A burst of changes is one reload, `macDebounce` after the last.
    private func observeMacChanges() -> [NSObjectProtocol] {
        let storeChanged = center.addObserver(forName: .CNContactStoreDidChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.macEnabled() else { return }
                self.scheduleMacReload()
            }
        }
        let switchChanged = center.addObserver(forName: MacContactsSetting.didChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.scheduleMacReload() }
        }
        return [storeChanged, switchChanged]
    }

    private func scheduleMacReload() {
        pendingMacReload?.cancel()
        let delay = macDebounce
        pendingMacReload = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) } catch { return }
            await self?.photos?.reload()
        }
    }
}
