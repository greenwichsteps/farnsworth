import Foundation

/// New mail before history, per account (GRE-584).
///
/// Gmail limits how many requests one user can have in flight at once. The backfill's batch requests
/// run many sub-requests at the same time, and a new-mail check (`history.list`) that landed while one
/// was in flight was refused: 16 times in 27, while every batch itself succeeded (live request log,
/// Mac mini, 2026-11-09). So the two take turns:
///
/// - the backfill takes the account's lane for ONE batch request at a time, and only when no new-mail
///   check is running or waiting;
/// - a new-mail check waits only for the batch request already in flight (about a second), and while it
///   waits or runs, the backfill does not start another.
///
/// Process-wide and keyed by account, since every `SyncEngine` for an account shares one Gmail user.
/// Waiting is a short poll rather than continuations: a missed wake-up would stall sync, a poll cannot.
///
/// **Every request, not only the new-mail check** (2026-11-10 product review): during a first sync
/// on the mini, opening an email was refused five times and took 1 min 45 s, Settings' Vacation and
/// Filters reads were refused, and even the new-mail check failed, because the backfill's listing of
/// every message id (271 pages) ran outside the lane. Now `LiveGmailAPI` sends each request through
/// `request(account:)`: the backfill's requests (made with `backfillAccount` set) take the background
/// lane one at a time, and everything else (opening mail, attachments, Settings, sending, the
/// new-mail check) is foreground, so the backfill yields to it.
public actor SyncTraffic {
    public static let shared = SyncTraffic()

    /// Set by the backfill around its own requests, so the transport puts them in the background lane.
    @TaskLocal public static var backfillAccount: String?

    private var backgroundBusy: Set<String> = []
    /// Per account, when the backfill may go again after Gmail refused something that was not the
    /// backfill's. Live, Gmail's limit REMEMBERED: once the backfill pushed the account over, the
    /// new-mail check was refused for tens of seconds even while the backfill took turns with it
    /// (mini, 2026-11-10: 20 refusals in 5 minutes, every backfill batch accepted). Taking turns is
    /// not enough; the backfill has to stop and let the account cool down.
    private var cooldownUntil: [String: ContinuousClock.Instant] = [:]
    /// How long the last cooldown was, per account, so a repeat doubles it.
    private var lastCooldown: [String: Duration] = [:]
    public static let firstCooldown: Duration = .seconds(30)
    public static let maxCooldown: Duration = .seconds(300)
    private var foreground: [String: Int] = [:]   // requests waiting or running ahead of the backfill
    private let tick: Duration
    /// The least time between the end of one backfill request and the start of the next, per account.
    /// After a relaunch the listing's 271 pages went out back to back in about a minute and tipped the
    /// account over (mini, 2026-11-10); batches already have their own gap.
    private let backgroundSpacing: Duration
    private var lastBackgroundEnd: [String: ContinuousClock.Instant] = [:]

    public init(tick: Duration = .milliseconds(50), backgroundSpacing: Duration = .milliseconds(250)) {
        self.tick = tick
        self.backgroundSpacing = backgroundSpacing
    }

    /// One Gmail request for `account`: in the background lane when the calling task is that account's
    /// backfill, else ahead of it. Nil `account` (a client made before an account exists) is not paced.
    public func request<T: Sendable>(account: String?, _ op: @Sendable () async throws -> T) async throws -> T {
        guard let account else { return try await op() }
        if Self.backfillAccount == account {
            try await enterBackground(account)
            do { let value = try await op(); leaveBackground(account); return value }
            catch { leaveBackground(account); throw error }
        }
        await enterForeground(account)
        do { let value = try await op(); leaveForeground(account); return value }
        catch { leaveForeground(account); throw error }
    }

    /// A new-mail check starts: waits for the backfill's request in flight, if any, to finish.
    public func enterForeground(_ account: String) async {
        foreground[account, default: 0] += 1
        // Cancelled: stop waiting at once (the sleep would throw at once, and spin; review L1, 2026-11-11).
        // The request then fails fast with the cancellation, and `leaveForeground` still runs.
        while backgroundBusy.contains(account), !Task.isCancelled { try? await Task.sleep(for: tick) }
    }

    public func leaveForeground(_ account: String) {
        let n = (foreground[account] ?? 1) - 1
        foreground[account] = n > 0 ? n : nil
    }

    /// One backfill request may start: waits while a new-mail check is running or waiting. Throws only
    /// if the backfill is cancelled while it waits.
    /// Gmail refused a request that was not the backfill's: hold the backfill back. The first cooldown is
    /// `first`; one that comes while a cooldown is still running, or soon after, doubles it (to `maxCooldown`).
    ///
    /// A refusal DURING a cooldown changes nothing: it is the same episode (one request's retries,
    /// live, refused five times in 17 s), and doubling on each took the backfill out for 5 minutes.
    /// Only a refusal soon AFTER a cooldown ends means it was too short, and doubles the next.
    public func refused(_ account: String, first: Duration = SyncTraffic.firstCooldown, now: ContinuousClock.Instant = .now) {
        if let until = cooldownUntil[account], now < until { return }
        let soonAfter = cooldownUntil[account].map { now < $0 + (lastCooldown[account] ?? first) } ?? false
        let length = soonAfter ? min((lastCooldown[account] ?? first) * 2, Self.maxCooldown) : first
        lastCooldown[account] = length
        cooldownUntil[account] = now + length
    }

    private func coolingDown(_ account: String) -> Bool {
        guard let until = cooldownUntil[account] else { return false }
        return ContinuousClock.now < until
    }

    public func enterBackground(_ account: String) async throws {
        while foreground[account] != nil || backgroundBusy.contains(account) || coolingDown(account)
                || (lastBackgroundEnd[account].map { ContinuousClock.now < $0 + backgroundSpacing } ?? false) {
            try Task.checkCancellation()
            try await Task.sleep(for: tick)
        }
        backgroundBusy.insert(account)
    }

    public func leaveBackground(_ account: String) {
        backgroundBusy.remove(account)
        lastBackgroundEnd[account] = .now
    }

    /// For tests: the account's current cooldown length.
    public func cooldownLength(_ account: String) -> Duration? { lastCooldown[account] }

    /// For tests: how many requests are waiting or running ahead of the account's backfill, so a test can
    /// see one is queued instead of guessing from a sleep.
    public func aheadOfBackfill(_ account: String) -> Int { foreground[account] ?? 0 }

    /// For tests: whether anything holds or waits for the account's lane.
    public func isIdle(_ account: String) -> Bool { foreground[account] == nil && !backgroundBusy.contains(account) }
}
