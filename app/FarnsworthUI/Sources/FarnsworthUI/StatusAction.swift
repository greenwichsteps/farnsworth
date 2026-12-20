import Foundation

/// A button on the sidebar's transient status line.
///
/// Today this exists for one thing: Undo Send. The line has been purely informational since GRE-389
/// and does not hit-test, so an action is also the signal that it must — see `SidebarView.statusBar`.
///
/// Not `Sendable`, and it does not need to be: it is created, stored and run entirely on the main
/// actor, which is where both the coordinator and the view live.
@MainActor
public struct StatusAction {
    public let title: String
    /// The line this button belongs to, shown whenever no fresher message is up.
    ///
    /// It carries its own message because the two outlive each other: a triage confirmation fades in
    /// 1.2 seconds and an undo window lasts five to thirty. Without this the bar went blank with the
    /// button still live, and before that a triage line left "Archived [Undo]" on screen — which
    /// reads as undoing the archive, a thing this app really does offer, on ⌘Z.
    public let message: String
    /// Drawn as the bar's one large, centred control rather than a small button beside the line
    /// (GRE-549, Apple Mail's sidebar "Undo Send"): the only way to take a message back must not be
    /// missed in the seconds it exists.
    public let prominent: Bool
    /// The line itself is the control, drawn as a link, with no button beside it (founder,
    /// 2026-11-24): "Sign in again to <address>." over a separate "Sign In…" said the same thing twice.
    public let isLine: Bool
    /// When not empty, the control is a menu of these instead of one button, and `run` is not used:
    /// Undo Send while several sends are held, one item per message (founder, 2026-12-03).
    public let choices: [Choice]
    public let run: () -> Void
    public init(title: String, message: String, prominent: Bool = false, isLine: Bool = false,
                choices: [Choice] = [], run: @escaping () -> Void) {
        self.title = title
        self.message = message
        self.prominent = prominent
        self.isLine = isLine
        self.choices = choices
        self.run = run
    }

    /// One item of a menu control.
    public struct Choice {
        public let title: String
        public let run: () -> Void
        public init(title: String, run: @escaping () -> Void) { self.title = title; self.run = run }
    }
}
