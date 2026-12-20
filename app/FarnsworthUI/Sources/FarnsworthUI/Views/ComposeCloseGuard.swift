import AppKit
import SwiftUI

/// Asks before a compose window closes on an unsaved draft (founder, 2026-09-23).
///
/// Escape already asked, through a SwiftUI `confirmationDialog`. The red button and ⌘W did not: they
/// closed, and `finalizeOnClose` saved the draft on the way out, so nothing was lost but nothing was
/// said either. **Two routes out of one window answering the same question differently is how they
/// drift**, so the dialog is gone and all four routes now raise this one alert: Escape and Cancel
/// call `performClose`, which is what the red button and ⌘W already call.
///
/// Same shape as `SettingsCloseGuard`, and for the same reasons: it CHAINS rather than replaces the
/// delegate, and its state arrives as VALUES rather than closures reading the model, because a
/// closure evaluated inside the delegate is somewhere SwiftUI is not watching and nothing would
/// re-run it.
struct ComposeCloseGuard: NSViewRepresentable {
    let isDirty: Bool
    /// Writes the draft and says whether it landed (GRE-518 item 2). The window closes only on true.
    /// It used to close regardless, on the reasoning that "the message is still in front of them",
    /// which stopped being true the moment the window closed over a save that had not happened.
    let save: @MainActor () async -> Bool
    /// Puts the pre-session content back, so what is thrown away is only this session's edits. Runs
    /// AFTER the window has closed (founder, 2026-09-30), so it also finishes the close.
    let discard: @MainActor () async -> Void
    /// Called the moment Don't Save is chosen, before the window closes (`ComposeModel.beginDiscardOnClose`).
    let beginDiscard: @MainActor () -> Void

    func makeNSView(context: Context) -> NSView {
        let view = AttachingView()
        let coordinator = context.coordinator
        view.onWindow = { coordinator.attach(to: $0) }
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        context.coordinator.isDirty = isDirty
        context.coordinator.save = save
        context.coordinator.discard = discard
        context.coordinator.beginDiscard = beginDiscard
        // The dot in the close button, which is how macOS says "unsaved" before anyone tries to leave.
        view.window?.isDocumentEdited = isDirty
    }

    func makeCoordinator() -> Guard { Guard() }

    /// A view has no window at `makeNSView` time, so the attach waits for one.
    private final class AttachingView: NSView {
        var onWindow: ((NSWindow) -> Void)?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window { onWindow?(window) }
        }
    }

    @MainActor
    final class Guard: NSObject, NSWindowDelegate {
        var isDirty = false
        var save: @MainActor () async -> Bool = { true }
        var discard: @MainActor () async -> Void = {}
        /// Called synchronously, before the window closes, when Don't Save is chosen.
        var beginDiscard: @MainActor () -> Void = {}

        /// See `SettingsCloseGuard.previous` for why this is `nonisolated(unsafe)`: the chaining
        /// overrides are ObjC runtime entry points and cannot await.
        private nonisolated(unsafe) weak var previous: NSWindowDelegate?
        private var attached = false
        /// When the close was asked for, for the timing line in `windowWillClose`.
        private var closeAsked: ContinuousClock.Instant?

        /// Compose close timing (founder, 2026-09-30: closing "takes a moment"). Chained on, since
        /// overriding it here hides the previous delegate's.
        func windowWillClose(_ notification: Notification) {
            if let closeAsked { PerfTrace.log.notice("compose close: window closing \(PerfTrace.ms(closeAsked)) ms after asked") }
            previous?.windowWillClose?(notification)
        }

        func attach(to window: NSWindow) {
            guard !attached else { return }
            attached = true
            if window.delegate !== self { previous = window.delegate }
            window.delegate = self
        }

        func windowShouldClose(_ sender: NSWindow) -> Bool {
            closeAsked = .now
            guard isDirty else {
                PerfTrace.log.notice("compose close: clean, no prompt")
                return previous?.windowShouldClose?(sender) ?? true
            }

            let alert = NSAlert()
            alert.messageText = UnsavedDraftPrompt.title
            alert.informativeText = UnsavedDraftPrompt.message
            // The buttons and the mapping back come from one place, because `NSAlert` answers by
            // POSITION and a list written apart from its switch turns "Don't Save" into Cancel the
            // moment a button is inserted.
            for title in UnsavedChangesPrompt.buttons(canSave: true) { alert.addButton(withTitle: title) }
            alert.beginSheetModal(for: sender) { response in
                MainActor.assumeIsolated {
                    switch UnsavedChangesPrompt.answer(forResponse: response, canSave: true) {
                    case .cancel:
                        PerfTrace.log.notice("compose close: prompt canceled")
                    case .save:
                        // Closed only over a save that landed. Otherwise the window stays, and its
                        // banner says why (`ComposeModel.draftSaveError`).
                        Task { @MainActor in
                            let start = ContinuousClock.now
                            let saved = await self.save()
                            PerfTrace.log.notice("compose close: Save waited \(PerfTrace.ms(start)) ms, saved \(saved)")
                            if saved { self.forceClose(sender) }
                        }
                    case .discard:
                        // Discard REVERTS before closing, rather than just leaving. The 2s autosave
                        // may already have written this session's edits to Gmail, so walking away
                        // would keep exactly what the user asked to throw out (GRE-469).
                        // Closed FIRST (founder, 2026-09-30: the window waited 1-2 s on Gmail). The
                        // model is told before the close, so the close's own save stands aside, and
                        // the discard then runs with the window gone.
                        self.beginDiscard()
                        self.forceClose(sender)
                        // Registered, so quitting waits for it (`PendingCloseWork`, review 2026-10-02).
                        let discard = self.discard
                        PendingCloseWork.shared.run {
                            let start = ContinuousClock.now
                            await discard()
                            PerfTrace.log.notice("compose close: Don't Save finished \(PerfTrace.ms(start)) ms after the window closed")
                        }
                    }
                }
            }
            return false
        }

        private func forceClose(_ window: NSWindow) {
            window.isDocumentEdited = false
            window.close()
        }

        // MARK: chaining to whatever delegate was there first

        override nonisolated func responds(to selector: Selector!) -> Bool {
            super.responds(to: selector) || (previous?.responds(to: selector) ?? false)
        }

        override nonisolated func forwardingTarget(for selector: Selector!) -> Any? {
            if super.responds(to: selector) { return nil }
            return previous
        }
    }
}
