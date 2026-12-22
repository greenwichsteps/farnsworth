import AppKit
import SwiftUI

/// Gmail's single keys for one mailbox window (GRE-404). ONE local key-down monitor, consulted at the
/// moment of every key: it claims a key only when `KeyRouterGate` allows it (Gmail preset, the list's
/// table or an email view is first responder, no modal, no modifier but Shift), and only a key
/// `GmailKeymap` binds, or a Gmail key it reserves (swallowed, nothing else). Every other key goes on
/// exactly as before, to the menus, type-select, WebKit or a text field.
///
/// The menu bar still owns every ⌘ key (`MailboxCommands.swift`): this binds no key a menu item has, so
/// the one-owner-per-key rule holds. ⌘⌫ is the one key that is also text editing, so while text is being
/// edited it goes to the text instead of on to the menu (`editsText`).
@MainActor
final class MailboxKeyRouter {
    private let coordinator: MailboxCoordinator
    private weak var window: NSWindow?
    /// The list's table, remembered the last time it had the keyboard, so `j`/`k` typed in an email can
    /// still drive it with its own arrow handling (which scrolls and pages). Weak: SwiftUI owns it.
    private weak var listTable: NSTableView?
    private var monitor: Any?
    /// Edit > Undo, as ⌘Z sends it. A seam because a headless window has no responder chain to send to.
    var undo: () -> Void = { NSApp.sendAction(Selector(("undo:")), to: nil, from: nil) }
    /// The command a key last started, kept so a test can await it rather than sleep (a fixed wait failed
    /// on a slow CI runner). Nothing in the app reads it.
    private(set) var lastCommand: Task<Void, Never>?

    init(coordinator: MailboxCoordinator, window: NSWindow) {
        self.coordinator = coordinator
        self.window = window
    }

    func install() {
        guard monitor == nil else { return }
        // A local monitor runs on the main thread. The isolated closure answers with a Bool because
        // `NSEvent` is not Sendable and cannot be returned out of `assumeIsolated`; `handle` only ever
        // returns the event it was given or nil, so "passes" is the whole answer.
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let passes = MainActor.assumeIsolated { () -> Bool in
                guard let self else { return true }
                return self.handle(event) != nil
            }
            return passes ? event : nil
        }
    }

    func uninstall() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }

    /// Returns the event to let it go on, nil to consume it. A BOUND key whose action is unavailable is
    /// consumed silently, as a disabled menu shortcut is; passing it on would hand it to the list's
    /// type-select, which would open a different message (design, corrected 2026-10-14).
    func handle(_ event: NSEvent) -> NSEvent? {
        guard let window, event.windowNumber == window.windowNumber else { return event }
        let responder = window.firstResponder
        // In either preset, and before anything else: the menu is offered the key before the text field is,
        // so ⌘⌫ in the search field moved the selected conversation to Trash (review 2026-12-18, 2 #1).
        if Self.isDeleteToLineStart(event), let responder, Self.editsText(responder) {
            responder.keyDown(with: event)
            return nil
        }
        let kind = ResponderKind.classify(responder, pane: coordinator.keyboardPane)
        if kind == .list, let table = responder as? NSTableView { listTable = table }
        guard KeyRouterGate.mayConsider(preset: coordinator.keyboardPreset, responder: kind,
                                        isModal: coordinator.isModalPresented, modifiers: event.modifierFlags)
        else { return event }
        // A Gmail key we do not implement (`x`, `m`, ⇧R...): swallowed, so a Gmail habit never reaches
        // the list's type-select and opens another message (final review, 2026-10-14).
        if GmailKeymap.isReserved(event) { return nil }
        guard GmailKeymap.binding(for: event) != nil else { return event }
        // Bound, but a repeat of a key that acts once (a held `e`): swallow it, never pass it on.
        guard let action = GmailKeymap.action(for: event) else { return nil }

        switch action {
        case .next, .previous:
            let step = action == .next ? 1 : -1
            // The remembered table only while it is still in this window; otherwise the coordinator.
            if let table = kind == .list ? responder as? NSTableView : listTable, table.window === window {
                table.keyDown(with: Self.arrow(step > 0 ? .down : .up, like: event))
            } else {
                lastCommand = Task { _ = await coordinator.selectAdjacent(step) }
            }
        case .undo:
            undo()
        default:
            if let command = coordinator.keyCommand(action) { lastCommand = Task { await command() } }
        }
        return nil
    }

    /// ⌘⌫, the Mac's "delete to the start of the line", and Message > Move to Trash. Of the menu's keys it
    /// is the only one that edits text.
    private static func isDeleteToLineStart(_ event: NSEvent) -> Bool {
        event.keyCode == 51
            && event.modifierFlags.intersection([.command, .shift, .option, .control]) == .command
    }

    /// Whether typing would change text here: a text field (its editor is the first responder) or a field
    /// inside an email, which WebKit reports as `ResponderKind.classify` explains.
    private static func editsText(_ responder: NSResponder) -> Bool {
        if let text = responder as? NSTextView { return text.isEditable }
        if let web = responder as? PaneScrollingWebView { return web.inputContext != nil }
        return false
    }

    private enum Arrow { case up, down }

    /// The table's own Down/Up arrow, so `j`/`k` move, scroll, open and page exactly as the arrows do.
    private static func arrow(_ arrow: Arrow, like event: NSEvent) -> NSEvent {
        let scalar = UnicodeScalar(arrow == .down ? NSDownArrowFunctionKey : NSUpArrowFunctionKey)!
        let chars = String(Character(scalar))
        return NSEvent.keyEvent(with: .keyDown, location: event.locationInWindow,
                                modifierFlags: [.function, .numericPad], timestamp: event.timestamp,
                                windowNumber: event.windowNumber, context: nil, characters: chars,
                                charactersIgnoringModifiers: chars, isARepeat: event.isARepeat,
                                keyCode: arrow == .down ? 125 : 126)!
    }
}

/// Installs a `MailboxKeyRouter` on the window this view lands in, and removes it when the view
/// leaves that window. Zero-sized, like `WindowChrome`.
struct MailboxKeyRouterHost: NSViewRepresentable {
    let coordinator: MailboxCoordinator

    func makeNSView(context: Context) -> HostView { HostView(coordinator: coordinator) }
    func updateNSView(_ view: HostView, context: Context) {}

    final class HostView: NSView {
        private let coordinator: MailboxCoordinator
        private var router: MailboxKeyRouter?

        init(coordinator: MailboxCoordinator) {
            self.coordinator = coordinator
            super.init(frame: .zero)
        }

        @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            router?.uninstall()
            router = nil
            guard let window else { return }
            let router = MailboxKeyRouter(coordinator: coordinator, window: window)
            router.install()
            self.router = router
        }
    }
}
