import AppKit
import Observation

/// The compose window in front, so the menu bar's Message > Send can reach it (founder, 2026-11-10:
/// Send was only a button and ⌘Return, and the menu bar is where Mac users look for both). Compose
/// windows are hand-built `NSWindow`s, outside SwiftUI's scenes, so `@FocusedValue` cannot see them;
/// each window registers here while it is key and clears itself when it stops being.
@MainActor
@Observable
public final class FrontCompose {
    public static let shared = FrontCompose()

    /// Sends the front compose window's message; nil while no compose window is key.
    public private(set) var send: (() -> Void)?
    @ObservationIgnored private weak var owner: NSWindow?

    public init() {}

    /// Whether Message > Send can send now (GRE-293): a COPY of the front window's
    /// `ComposeModel.canSend`, which stays the one predicate. The window sets it as it comes to the
    /// front and whenever its value changes, so the menu bar observes this one Bool, which rarely
    /// changes, and not the body, recipients and files the predicate reads (fix round 1: reading the
    /// model from here made the menu re-render on every keystroke).
    public private(set) var canSend = false

    func became(_ window: NSWindow, canSend: Bool, send: @escaping () -> Void) {
        owner = window
        self.canSend = canSend
        self.send = send
    }

    /// The front window's `canSend` changed. Ignored from any other window.
    func update(_ window: NSWindow, canSend: Bool) {
        guard owner === window, self.canSend != canSend else { return }
        self.canSend = canSend
    }

    /// Only the window that registered may clear it: another compose window becoming key first
    /// already replaced it.
    func left(_ window: NSWindow) {
        guard owner === window else { return }
        owner = nil
        canSend = false
        send = nil
    }
}
