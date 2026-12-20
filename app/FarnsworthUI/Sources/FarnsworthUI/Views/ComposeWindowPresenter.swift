import AppKit
import SwiftUI

/// Opens each compose in its OWN window (founder, 2026-09-23: "can the compose window not be fully
/// independent of the main window? it certainly is in apple mail and [another Mac mail app]").
///
/// It was a `.sheet` on the mailbox window, which made writing a reply modal to reading mail: you
/// could not look at the message you were answering, could not have two drafts open, and could not
/// move the thing out of the way. Both references give a compose its own window, and so does every
/// mail client that predates them.
///
/// **This removes a hazard rather than adding one.** A sheet does not disable the main menu, so every
/// accelerator stayed live over it and AppKit offers key equivalents to the menu BEFORE the key
/// window's responder chain — which is how ⌘⌫ clearing a line of a draft once trashed the thread
/// behind it (GRE-440). `MailboxCoordinator.isModalPresented` exists to gate that, and compose no
/// longer needs to be in it: a real window is key, the mailbox window's `focusedSceneValue` is not
/// current, and the Message menu disables itself.
///
/// Built with AppKit rather than a SwiftUI `WindowGroup` deliberately. A `WindowGroup` scene cannot
/// see another scene's environment, so every seam (`composing`, `outbox`, `sendAs`, `bodyFetch`,
/// `attachmentFetch`, `selfAddress`, `palette`) would have to be threaded through the app target and
/// re-injected. `RootView` already holds all of them, so a hosting controller built there inherits
/// what it needs by construction.
@MainActor
public final class ComposeWindowPresenter {
    /// Held so the windows stay alive, and so a `deinit` does not close them. Cleared when each one
    /// closes; nothing else reads it.
    private var open: [NSWindow] = []
    private var observers: [any NSObjectProtocol] = []
    /// Where the next window goes, so several drafts do not land exactly on top of each other.
    private var cascade = NSPoint(x: 0, y: 0)

    public init() {}

    public var openCount: Int { open.count }

    /// The draft each open window is editing, as `account/draft id`, once it has one (a new message
    /// gets one at its first save). Opening that draft again brings its window forward (founder,
    /// 2026-11-04): two windows on one draft write over each other's saves. Keyed by the Gmail draft
    /// id because a draft's MESSAGE changes on every save, while its id does not.
    private var drafts: [ObjectIdentifier: String] = [:]

    /// The window already editing `draft`, if any.
    private func window(editing draft: String) -> NSWindow? {
        open.first { drafts[ObjectIdentifier($0)] == draft }
    }

    /// `content` is handed the action that closes the window it is about to go into. The window does
    /// not exist yet when the content is built, so it arrives through a box that is filled in a line
    /// later — which is also why the closure holds the window weakly.
    public func present<V: View>(title: String, content: (CloseComposeAction) -> V) {
        present(title: title, draft: nil) { close, _ in content(close) }
    }

    /// One window per draft: `draft` is what is being opened (`account/draft id`), or nil for a new
    /// message, and `content` is also handed the action by which its window names the draft it holds
    /// once that is known or changes. False, with that window brought forward, when `draft` is open.
    @discardableResult
    public func present<V: View>(title: String, draft: String?,
                                 content: (CloseComposeAction, @escaping @MainActor (String?) -> Void) -> V) -> Bool {
        if let draft, let existing = window(editing: draft) {
            if existing.isMiniaturized { existing.deminiaturize(nil) }
            existing.makeKeyAndOrderFront(nil)
            return false
        }
        let box = CloseBox()
        let register: @MainActor (String?) -> Void = { [weak self] name in
            guard let self, let window = box.window else { return }
            self.drafts[ObjectIdentifier(window)] = name
        }
        let controller = NSHostingController(rootView: content(CloseComposeAction { box.close?($0) }, register))
        // The window's minimum size follows the SwiftUI content's, so it cannot be dragged shorter
        // than the sheet needs to show its attachments (founder, 2026-09-28).
        controller.sizingOptions = [.minSize]
        let window = NSWindow(contentViewController: controller)
        window.title = title
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.setContentSize(NSSize(width: 620, height: 560))
        window.isReleasedWhenClosed = false   // we hold it; AppKit releasing it under us would crash
        // `performClose` runs the window's delegate, which is where the unsaved-draft prompt lives;
        // `close` skips it. Both are needed and the difference is the whole of `CloseComposeAction`.
        box.close = { [weak window] force in
            guard let window else { return }
            if force { window.close() } else { window.performClose(nil) }
        }
        box.window = window
        if let draft { drafts[ObjectIdentifier(window)] = draft }
        cascade = window.cascadeTopLeft(from: cascade)
        window.makeKeyAndOrderFront(nil)

        // Dropped from `open` when it closes, or every compose ever opened stays in memory and
        // `openCount` becomes a lie.
        // The window is captured directly rather than read off the notification: `Notification` is
        // not `Sendable`, and the identity we need is already in hand.
        let token = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification, object: window, queue: .main) { [weak self, weak window] _ in
                MainActor.assumeIsolated {
                    guard let self, let window else { return }
                    self.open.removeAll { $0 === window }
                    self.drafts[ObjectIdentifier(window)] = nil
                }
            }
        observers.append(token)
        open.append(window)
        return true
    }

    /// Closes every window at once, skipping their prompts. Tests only.
    func closeAllForTesting() {
        for window in open { window.close() }
        open.removeAll()
        drafts.removeAll()
    }

    /// Holds the close action, and the window, until the window exists.
    @MainActor private final class CloseBox {
        var close: (@MainActor (Bool) -> Void)?
        weak var window: NSWindow?
    }

    /// What the window is called. A draft with no subject yet is "New Message", the way Apple Mail
    /// names it, rather than an empty title bar.
    public static func title(for subject: String) -> String {
        let trimmed = subject.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "New Message" : trimmed
    }
}
