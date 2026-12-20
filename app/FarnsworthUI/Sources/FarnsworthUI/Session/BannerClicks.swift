import Foundation

/// Holds a clicked new-mail banner until the mailbox can open it (review 2026-12-18, 5 #2).
///
/// A click can launch the app, long before there is a session, or arrive with the mailbox window closed.
/// The app keeps one of these for its whole life; `ready` answers the coordinator of a mailbox window that
/// is up, and `openMailbox` brings one up and returns once it is ready or it gave up. One click is held,
/// the latest: it is the one the person is waiting for.
@MainActor
public final class BannerClicks {
    private let ready: () -> MailboxCoordinator?
    private let openMailbox: () async -> Void
    private var pending: BannerClick?
    /// The click being opened, which may be waiting on a sync. A later click replaces it.
    private(set) var opening: Task<Void, Never>?

    public init(ready: @escaping () -> MailboxCoordinator?, openMailbox: @escaping () async -> Void) {
        self.ready = ready
        self.openMailbox = openMailbox
    }

    public func receive(_ click: BannerClick) {
        pending = click
        if ready() != nil { flush(); return }
        Task {
            await openMailbox()
            flush()
        }
    }

    /// Opens the held click if the mailbox is ready. Called again when a session becomes ready, for a
    /// click that outlasted `openMailbox`'s wait (a sign-in in between).
    public func flush() {
        guard let click = pending, let coordinator = ready() else { return }
        pending = nil
        opening?.cancel()
        opening = Task { await coordinator.openBanner(click) }
    }
}
