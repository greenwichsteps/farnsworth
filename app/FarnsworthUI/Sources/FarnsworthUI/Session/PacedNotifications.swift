import Foundation
import MailStore

/// Gives each new-mail banner a moment on screen (founder, 2026-11-24: two emails arriving together
/// showed the first banner for half a second before the second covered it).
///
/// macOS decides how long a banner stays up (about five seconds) and offers no way to change it; what
/// the app controls is when it posts. So this sits in front of the real `Notifying` and:
/// - posts in arrival order, oldest first, so the newest banner ends on top;
/// - waits until `spacing` has passed since the previous banner before posting the next;
/// - keeps at most `maxWaiting` banners waiting, folding the rest into one "N more new messages", so
///   a burst never trickles in over half a minute;
/// - drops a banner whose message was read while it waited (`stillUnread`);
/// - plays the sound only on a banner that follows `quietBeforeChime` with no banner, so a burst (the
///   Mac waking to a morning's mail) chimes once, on its first (founder, 2026-11-25).
///
/// An actor, so a sync that lands while banners are still waiting joins the same queue: one drain
/// runs at a time, and a second `notify` only adds to it.
public actor PacedNotifications: Notifying {
    private let inner: any Notifying
    private let spacing: Duration
    private let maxWaiting: Int
    private let quietBeforeChime: Duration = .seconds(NewMailSound.quietBeforeChime)
    private let posted: @Sendable () -> Void
    private let now: @Sendable () async -> Duration
    private let sleep: @Sendable (Duration) async -> Void
    private let stillUnread: @Sendable (MessageRef) async -> Bool

    private var queue: [NewMailAlert] = []
    private var lastPosted: Duration?
    private var draining = false

    public init(wrapping inner: any Notifying, spacing: Duration = .seconds(4), maxWaiting: Int = 3,
                now: @escaping @Sendable () async -> Duration,
                sleep: @escaping @Sendable (Duration) async -> Void,
                stillUnread: @escaping @Sendable (MessageRef) async -> Bool,
                posted: @escaping @Sendable () -> Void = {}) {
        self.inner = inner
        self.posted = posted
        self.spacing = spacing
        self.maxWaiting = maxWaiting
        self.now = now
        self.sleep = sleep
        self.stillUnread = stillUnread
    }

    /// Real time: a monotonic clock and `Task.sleep`. `posted` is told of each banner as it goes out, so
    /// the notification extension does not chime again right after one (`PushState.claimSound`).
    public init(wrapping inner: any Notifying, stillUnread: @escaping @Sendable (MessageRef) async -> Bool,
                posted: @escaping @Sendable () -> Void = {}) {
        let start = ContinuousClock.now
        self.init(wrapping: inner, now: { start.duration(to: .now) },
                  sleep: { try? await Task.sleep(for: $0) }, stillUnread: stillUnread, posted: posted)
    }

    /// `alerts` come newest first, as `NewMailAlerts.build` makes them.
    public func notify(_ alerts: [NewMailAlert]) async {
        queue += alerts.reversed()
        fold()
        guard !draining else { return }
        draining = true
        defer { draining = false }
        while !queue.isEmpty {
            if let lastPosted {
                let wait = lastPosted + spacing - (await now())
                if wait > .zero { await sleep(wait) }
            }
            // Taken after the wait: a sync that landed meanwhile has already been folded in.
            let next = queue.removeFirst()
            guard await stillUnread(MessageRef(accountId: next.accountId, id: next.messageID)) else { continue }
            var shown = next
            let at = await now()
            if let lastPosted, at - lastPosted < quietBeforeChime { shown.chimes = false }
            await inner.notify([shown])
            lastPosted = at
            posted()
        }
    }

    @MainActor public func setBadge(_ count: Int) { inner.setBadge(count) }

    /// At most `maxWaiting` banners wait behind the one about to post; past that, the waiting ones
    /// after the first few become one summary. Idle, the queue's first banner posts at once, so it does
    /// not count as waiting.
    private func fold() {
        let limit = maxWaiting + (draining ? 0 : 1)
        guard queue.count > limit else { return }
        let keep = limit - 1
        queue = Array(queue.prefix(keep)) + [Self.summary(of: Array(queue.dropFirst(keep)))]
    }

    /// One banner for several: how many, and who from. A click opens the newest, the last given.
    static func summary(of alerts: [NewMailAlert]) -> NewMailAlert {
        let count = alerts.reduce(0) { $0 + $1.messageCount }
        var names: [String] = []
        for a in alerts where a.messageCount == 1 && !names.contains(a.title) { names.append(a.title) }
        let unnamed = alerts.contains { $0.messageCount != 1 }
        let body: String
        switch (names.count, unnamed) {
        case (0, _): body = "in your mail"
        case (1, false): body = "From \(names[0])"
        case (2, false): body = "From \(names[0]) and \(names[1])"
        case (3, false): body = "From \(names[0]), \(names[1]) and \(names[2])"
        case (1, true): body = "From \(names[0]) and others"
        case (_, true) where names.count <= 2: body = "From \(names.joined(separator: ", ")) and others"
        default:
            let others = names.count - 2
            body = unnamed ? "From \(names[0]), \(names[1]) and others"
                           : "From \(names[0]), \(names[1]) and \(others) others"
        }
        let newest = alerts[alerts.count - 1]
        return NewMailAlert(accountId: newest.accountId, messageID: newest.messageID,
                            title: "\(count) more new messages", body: body, messageCount: count)
    }
}
