import Foundation
import os

/// Timing lines for the "All Mail feels a bit slow" investigation (founder, 2026-09-29): switching
/// into a mailbox, each page the list loads after it, and opening a message. Measurement only; nothing
/// here changes what the app does. Read back with:
///
///     log show --last 30m --style compact --predicate \
///       'subsystem == "com.greenwichsteps.farnsworth" AND category == "perf"'
///
/// Logged at `notice` so the lines are kept on disk without a logging profile. Nothing identifying is
/// logged: mailbox kind, counts and milliseconds only, never a subject, address or id.
enum PerfTrace {
    static let log = Logger(subsystem: "com.greenwichsteps.farnsworth", category: "perf")

    static func ms(_ start: ContinuousClock.Instant, _ end: ContinuousClock.Instant = .now) -> Int {
        let d = end - start
        return Int(d.components.seconds) * 1000 + Int(d.components.attoseconds / 1_000_000_000_000_000)
    }

    /// A mailbox's kind, never its name: a user label's name is the user's own words.
    static func kind(_ item: SidebarItem) -> String {
        switch item {
        case .systemLabel(let id, _): id
        case .userLabel: "userLabel"
        case .category(let c): "category.\(c)"
        case .allMail: "allMail"
        case .outbox: "outbox"
        }
    }

    /// When the main thread is next free after `start`, logged as `what`. Scheduled right after rows are
    /// assigned, it approximates what SwiftUI and AppKit then spend on the main thread applying them.
    @MainActor
    static func mainFree(after start: ContinuousClock.Instant, _ what: String) {
        DispatchQueue.main.async {
            log.notice("\(what, privacy: .public) main-free +\(ms(start)) ms")
        }
    }
}
