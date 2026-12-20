import Foundation

/// Keeps the window's `UndoManager` in step with the coordinator's single pending record (GRE-414).
///
/// The coordinator holds ONE reversible action, not a stack, so the manager must hold ONE
/// registration. Without the clear they accumulated, one per triage action: after the first ⌘Z the
/// Edit menu stayed enabled on a coordinator whose `pendingUndo` was already nil, and every further
/// press did nothing at all (whole-branch review, I4).
///
/// A named function rather than three lines inside a SwiftUI `.onChange`, because a view modifier is
/// invisible to the suite and this repo has already watched a rule living in one get deleted with
/// everything still green (GRE-474 item 1). `UndoManager` needs no window, so this is testable as is.
@MainActor
enum TriageUndoRegistration {
    static func apply(_ pending: TriageUndo?, to manager: UndoManager, target: MailboxCoordinator) {
        apply(pending, to: manager, target: target) { coordinator in
            Task { @MainActor in await coordinator.undo() }
        }
    }

    /// The body, with the undo action handed in.
    ///
    /// It is a parameter so a test can COUNT how many times the manager invokes it, which is the only
    /// thing that tells a cleared registration from a kept one. `canUndo` cannot: measured, two
    /// registrations in one run-loop turn land in one group, and a single `undo()` pops that group
    /// whether it holds one action or two. A test asserting `canUndo` after an undo therefore passes
    /// with this whole clear deleted, which is how the first version of it was written.
    ///
    /// Scoped to `target`, so the compose sheet's typing undo, registered against its own text
    /// storage, is untouched.
    static func apply<Target: AnyObject>(_ pending: TriageUndo?, to manager: UndoManager,
                                         target: Target,
                                         performing undo: @escaping (Target) -> Void) {
        manager.removeAllActions(withTarget: target)
        guard let pending else { return }
        manager.registerUndo(withTarget: target, handler: undo)
        // Makes the menu read "Undo Archive" rather than a bare "Undo".
        manager.setActionName(pending.name)
    }
}
