import Foundation

/// How many mailbox windows drive a sync now, across the whole app (founder, 2026-12-20). Each window
/// has its own session and coordinator, so no one coordinator can tell whether it was the last; the
/// Dock badge, which nothing updates without a window, clears only when this reaches zero.
@MainActor
final class MailboxWindowCount {
    static let shared = MailboxWindowCount()
    private(set) var open = 0

    func opened() { open += 1 }

    /// One closed (never below zero). True when it was the last.
    @discardableResult
    func closed() -> Bool {
        guard open > 0 else { return false }
        open -= 1
        return open == 0
    }
}
