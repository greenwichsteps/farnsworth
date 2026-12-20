import Foundation

/// When the app asks `PushRegistrar` to refresh (GRE-284): once at `start()`, every `period` (a day)
/// while the app runs, and whenever an account's `push.enabled.<id>` or `NotificationSetting` changes.
///
/// The change is noticed through UserDefaults rather than at each place that writes it: three models
/// write `NotificationSetting` today, and the push switch (Task 12) is a fourth. A default changing
/// does not by itself refresh: after `settle` of quiet the switches are read again and a refresh runs
/// only when they differ from the last read, so a window frame or a sidebar fold costs one read of
/// the defaults and no network. The registrar keeps its state in `PushState` (the shared keychain),
/// and its one-time removal of step 1's `push.key.*` and `push.deviceId` touches no switch, so it
/// never starts another refresh.
///
/// `refresh` is fire-and-forget: it runs off the main actor, and the registrar coalesces overlaps.
@MainActor
public final class PushRefreshSchedule {
    private let defaults: UserDefaults
    private let settle: Duration
    private let period: Duration
    private let refresh: @Sendable () async -> Void

    /// Called on each `period` tick (not at `start()`, not on a switch change), on the main actor. The
    /// subscription's daily entitlement refresh rides this rather than a second timer. The tick awaits it and
    /// only then refreshes push, so registration reads the entitlement just renewed, not the one that ran out.
    public var onPeriod: (@MainActor () async -> Void)?

    private var observer: NSObjectProtocol?
    private var timer: Task<Void, Never>?
    private var pendingCheck: Task<Void, Never>?
    private var lastSwitches: [String: String] = [:]

    public init(defaults: UserDefaults = .standard, settle: Duration = .seconds(1),
                period: Duration = .seconds(24 * 60 * 60),
                refresh: @escaping @Sendable () async -> Void) {
        self.defaults = defaults
        self.settle = settle
        self.period = period
        self.refresh = refresh
    }

    /// Refreshes now, then on every switch change and every `period`. Calling it twice does nothing.
    public func start() {
        guard observer == nil else { return }
        lastSwitches = Self.switches(in: defaults)
        observer = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: defaults, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.defaultsChanged() }
        }
        let period = self.period
        timer = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: period)
                guard !Task.isCancelled else { return }
                if let onPeriod = self?.onPeriod { await onPeriod() }
                guard !Task.isCancelled else { return }
                self?.refreshNow()
            }
        }
        refreshNow()
    }

    public func stop() {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        timer?.cancel(); timer = nil
        pendingCheck?.cancel(); pendingCheck = nil
    }

    /// A refresh now, without waiting for it. For Settings (Task 12) after something the defaults do
    /// not show changed, such as a sign-in that granted the identity scopes.
    public func refreshNow() {
        let refresh = self.refresh
        Task.detached { await refresh() }
    }

    private func defaultsChanged() {
        pendingCheck?.cancel()
        let settle = self.settle
        pendingCheck = Task { [weak self] in
            try? await Task.sleep(for: settle)
            guard !Task.isCancelled, let self else { return }
            let now = Self.switches(in: self.defaults)
            guard now != self.lastSwitches else { return }
            self.lastSwitches = now
            self.refreshNow()
        }
    }

    /// Every account's push switch and `NotificationSetting`, as stored.
    static func switches(in defaults: UserDefaults) -> [String: String] {
        var out: [String: String] = [:]
        for (key, value) in defaults.dictionaryRepresentation()
        where key.hasPrefix("push.enabled.") || key.hasPrefix(NotificationDefaults.key("")) {
            out[key] = "\(value)"
        }
        return out
    }
}
