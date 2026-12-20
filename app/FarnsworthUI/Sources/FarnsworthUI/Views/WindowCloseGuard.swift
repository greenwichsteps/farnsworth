import AppKit
import SwiftUI

/// Stops the Settings window closing on unsaved vacation edits without saying so (founder, 2026-09-23).
///
/// Nothing else in Settings needs this, because nothing else in Settings defers a write. Attach it to
/// the WINDOW's view, not to the Vacation pane: the edits outlive a trip to General, so the window can
/// be closed from a tab that shows none of them.
///
/// The state arrives as VALUES rather than closures on purpose. A closure reading the model would be
/// evaluated inside the delegate, where SwiftUI is not watching, so nothing would ever re-run this and
/// the close button's edited dot would never appear. Read as values, the body depends on them and
/// `updateNSView` runs on every change.
struct WindowCloseGuard: NSViewRepresentable {
    let isDirty: Bool
    let canSave: Bool
    let blocker: String?
    /// Runs the save and reports what happened: nil on success, otherwise why it failed. A failed save
    /// keeps the window open rather than closing over the thing it could not write.
    let save: @MainActor () async -> String?

    func makeNSView(context: Context) -> NSView {
        let view = AttachingView()
        let coordinator = context.coordinator
        view.onWindow = { coordinator.attach(to: $0) }
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        context.coordinator.isDirty = isDirty
        context.coordinator.canSave = canSave
        context.coordinator.blocker = blocker
        context.coordinator.save = save
        // The close button's dot, which is how macOS says "unsaved" without a word. Free, and the only
        // part of this that is visible before the user tries to leave.
        view.window?.isDocumentEdited = isDirty
    }

    func makeCoordinator() -> SettingsCloseGuard { SettingsCloseGuard() }

    /// A view has no window at `makeNSView` time, so the attach waits for one.
    private final class AttachingView: NSView {
        var onWindow: ((NSWindow) -> Void)?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window { onWindow?(window) }
        }
    }
}

/// The window delegate itself.
///
/// It CHAINS rather than replaces: SwiftUI owns this window and may already be its delegate, so the
/// previous one is kept and every message this class does not implement is forwarded on. Replacing it
/// outright would silently take away whatever SwiftUI does with the Settings window.
@MainActor
final class SettingsCloseGuard: NSObject, NSWindowDelegate {
    var isDirty = false
    var canSave = false
    var blocker: String?
    var save: @MainActor () async -> String? = { nil }

    /// `nonisolated(unsafe)` for one reason, and it is the narrowest in the file: the two chaining
    /// overrides below are ObjC runtime entry points, which are `nonisolated` by inheritance and cannot
    /// be made to await. Every write to this happens in `attach`, on the main actor, before the window
    /// can be asked anything. Reading it from a `MainActor.assumeIsolated` instead does not compile,
    /// because `forwardingTarget` returns `Any?` and that is not `Sendable`.
    private nonisolated(unsafe) weak var previous: NSWindowDelegate?
    private var attached = false

    func attach(to window: NSWindow) {
        guard !attached else { return }
        attached = true
        if window.delegate !== self { previous = window.delegate }
        window.delegate = self
    }

    /// The whole point. Returning false holds the window open while the sheet asks; each answer then
    /// closes it, or does not, on its own.
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard isDirty else { return previous?.windowShouldClose?(sender) ?? true }

        let canSave = self.canSave
        let alert = NSAlert()
        alert.messageText = UnsavedChangesPrompt.title
        alert.informativeText = UnsavedChangesPrompt.message(blocker: blocker)
        for title in UnsavedChangesPrompt.buttons(canSave: canSave) { alert.addButton(withTitle: title) }
        alert.beginSheetModal(for: sender) { response in
            MainActor.assumeIsolated {
                switch UnsavedChangesPrompt.answer(forResponse: response, canSave: canSave) {
                case .cancel:
                    break
                case .discard:
                    self.forceClose(sender)
                case .save:
                    Task { @MainActor in
                        guard let why = await self.save() else { self.forceClose(sender); return }
                        // Say so HERE rather than leaving the footer to. The user may well be on the
                        // General tab, where the Vacation pane's error is not on screen, and a window
                        // that simply refuses to close explains nothing.
                        self.reportFailedSave(why, on: sender)
                    }
                }
            }
        }
        return false
    }

    private func reportFailedSave(_ why: String, on window: NSWindow) {
        let alert = NSAlert()
        alert.messageText = "Couldn't save your vacation responder."
        alert.informativeText = why
        alert.addButton(withTitle: "OK")
        alert.beginSheetModal(for: window, completionHandler: nil)
    }

    /// `NSWindow.close()` does not consult `windowShouldClose`, so this cannot loop back into the alert.
    /// The edited dot is cleared first, or the window carries it into the next time Settings is opened.
    private func forceClose(_ window: NSWindow) {
        window.isDocumentEdited = false
        window.close()
    }

    // MARK: chaining to whatever delegate was there first

    override nonisolated func responds(to selector: Selector!) -> Bool {
        super.responds(to: selector) || (previous?.responds(to: selector) ?? false)
    }

    override nonisolated func forwardingTarget(for selector: Selector!) -> Any? {
        (previous?.responds(to: selector) ?? false) ? previous : nil
    }
}
