import AppKit
import SwiftUI

/// The Unsubscribe alerts as an `NSAlert` sheet, built here so their buttons can be checked (GRE-574
/// re-review, the GRE-575 `AttachmentAlert` shape).
///
/// NSAlert, not SwiftUI's `.alert`, so the key equivalents are AppKit's documented ones and a test can
/// read them. `UnsubscribeDialog.choices` puts the safe answer first. In the confirmation and the failure
/// alert that is Cancel, and it is the blue default: AppKit gives a button titled "Cancel" Escape and
/// then gives NO button Return, which left two gray buttons (founder, 2026-11-10), so Cancel takes Return
/// explicitly. Escape still cancels (NSAlert handles it itself), and the outward action still needs a
/// click (`testTheAlertPutsTheSafeButtonFirst`). In the archive question Archive (local, undoable) is
/// first and takes Return, and Keep takes Escape.
enum UnsubscribeAlert {
    static func make(_ dialog: UnsubscribeDialog) -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = dialog.title
        alert.informativeText = dialog.message
        for (index, choice) in dialog.choices.enumerated() {
            let button = alert.addButton(withTitle: choice.title)
            // The first button already has Return. A later cancel button gets Escape explicitly: NSAlert
            // gives it only to a button titled "Cancel", and Keep is not.
            if index > 0, choice.isCancel { button.keyEquivalent = "\u{1b}" }
            if index == 0, choice.isCancel { button.keyEquivalent = "\r" }
        }
        return alert
    }

    /// The choice an alert's response stands for; nil for anything else (the sheet torn down).
    static func choice(for response: NSApplication.ModalResponse, in dialog: UnsubscribeDialog) -> UnsubscribeDialog.Choice? {
        let index = response.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
        return dialog.choices.indices.contains(index) ? dialog.choices[index] : nil
    }

}

/// What the sheet controller should do when the wanted dialog, the sheet on screen or the window
/// changes (GRE-574 re-review). Pure, so the decisions are tested without putting up a sheet.
enum UnsubscribeSheetDecision: Equatable {
    case nothing
    /// No window yet: present once the view has one.
    case wait
    case present(UnsubscribeDialog)
    /// The sheet on screen is no longer wanted (the selection moved, the dialog went): take it down.
    /// A dismissed confirmation does nothing and needs no status line.
    case dismiss

    static func decide(showing: UnsubscribeDialog?, wanted: UnsubscribeDialog?, answered: UnsubscribeDialog?,
                       hasWindow: Bool) -> UnsubscribeSheetDecision {
        if let showing { return showing == wanted ? .nothing : .dismiss }
        // Just answered and the coordinator has not caught up yet: do not ask the same question twice.
        guard let wanted, wanted != answered else { return .nothing }
        return hasWindow ? .present(wanted) : .wait
    }
}

/// Owns the one Unsubscribe sheet on a window. The window is the PRESENTING VIEW's (never the key
/// window), and nothing here ever runs a modal session.
@MainActor
final class UnsubscribeSheetController {
    typealias Begin = @MainActor (NSAlert, NSWindow, @escaping @MainActor (NSApplication.ModalResponse) -> Void) -> Void
    typealias End = @MainActor (NSAlert, NSWindow) -> Void

    private(set) weak var window: NSWindow?
    private(set) var showing: (dialog: UnsubscribeDialog, alert: NSAlert)?
    private var answered: UnsubscribeDialog?
    private var wanted: UnsubscribeDialog?
    /// The user's answer, for the coordinator. Not called for a sheet this controller took down.
    var act: @MainActor (UnsubscribeDialog, UnsubscribeDialog.Choice?) -> Void = { _, _ in }
    private let begin: Begin
    private let end: End

    init(begin: @escaping Begin = { alert, window, done in
            alert.beginSheetModal(for: window) { response in Task { @MainActor in done(response) } }
         },
         end: @escaping End = { alert, window in window.endSheet(alert.window, returnCode: .abort) }) {
        self.begin = begin; self.end = end
    }

    func attach(to window: NSWindow) {
        self.window = window
        apply()
    }

    func update(wanted: UnsubscribeDialog?) {
        self.wanted = wanted
        if wanted != answered { answered = nil }
        apply()
    }

    private func apply() {
        switch UnsubscribeSheetDecision.decide(showing: showing?.dialog, wanted: wanted, answered: answered,
                                               hasWindow: window != nil) {
        case .nothing, .wait: return
        case .dismiss:
            guard let (_, alert) = showing, let window else { showing = nil; return }
            showing = nil   // first, so the completion this triggers is known to be ours
            end(alert, window)
            apply()         // a newer dialog may be waiting
        case .present(let dialog):
            guard let window else { return }
            let alert = UnsubscribeAlert.make(dialog)
            showing = (dialog, alert)
            begin(alert, window) { [weak self] response in
                guard let self, let current = self.showing, current.alert === alert else { return }   // ours: ignored
                self.showing = nil
                self.answered = dialog
                self.act(dialog, UnsubscribeAlert.choice(for: response, in: dialog))
                self.apply()
            }
        }
    }
}

/// Puts the coordinator's Unsubscribe dialog up as a sheet on the window this view is in.
struct UnsubscribeAlertHost: NSViewRepresentable {
    let dialog: UnsubscribeDialog?
    let act: @MainActor (UnsubscribeDialog, UnsubscribeDialog.Choice?) -> Void

    func makeCoordinator() -> UnsubscribeSheetController { UnsubscribeSheetController() }

    func makeNSView(context: Context) -> NSView {
        let view = WindowWatchingView()
        let controller = context.coordinator
        view.onWindow = { controller.attach(to: $0) }
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        context.coordinator.act = act
        context.coordinator.update(wanted: dialog)
    }

    /// A view has no window at `makeNSView` time, so the controller is told when it gets one.
    final class WindowWatchingView: NSView {
        var onWindow: ((NSWindow) -> Void)?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window { onWindow?(window) }
        }
    }
}

/// Hosts the sheet behind the content and acts on the user's answer.
struct UnsubscribeAlertPresenter: ViewModifier {
    let coordinator: MailboxCoordinator

    func body(content: Content) -> some View {
        content.background(UnsubscribeAlertHost(dialog: coordinator.unsubscribeDialog) { dialog, choice in
            // Only if it is still the pending dialog: the pane may have moved on meanwhile (review I1).
            guard coordinator.unsubscribeDialog == dialog else { return }
            switch choice?.action {
            case .unsubscribe(let method)?: Task { await coordinator.unsubscribe(dialog, by: method) }
            case .archive?: Task { await coordinator.archiveAfterUnsubscribe(dialog) }
            case .dismiss?, nil: coordinator.dismissUnsubscribe()
            }
        })
    }
}
