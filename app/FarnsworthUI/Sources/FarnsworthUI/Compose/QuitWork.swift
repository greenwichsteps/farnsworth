import Foundation

/// What quitting now would leave undone in the open compose windows, as it stands when the wait ends.
/// Empty means the app may close without asking.
public struct QuitRisk: Equatable, Sendable {
    /// Messages whose Send was still running, or failed, while quitting waited.
    var unsent = 0
    /// Whether any of `unsent` holds text Gmail may not have either.
    var unsentTextAtRisk = false
    /// Other windows whose text differs from the last save that landed.
    var unsaved = 0

    public var isEmpty: Bool { unsent == 0 && unsaved == 0 }

    // The alert. It says "closes", never "quit", as all user-facing copy does.
    public var title: String {
        if unsent == 0 { return "Some messages couldn't be saved to Drafts." }
        if unsaved > 0 { return "Some messages haven't been sent or saved to Drafts." }
        return unsent == 1 ? "A message hasn't been sent yet." : "Some messages haven't been sent yet."
    }

    public var message: String {
        if unsent == 0 { return "If Farnsworth closes now, what you wrote in them since the last save is lost." }
        if unsaved > 0 || (unsentTextAtRisk && unsent > 1) {
            return "If Farnsworth closes now, they may not be sent, and what you wrote in them since the last save may be lost."
        }
        if unsentTextAtRisk {
            return "If Farnsworth closes now, it may not be sent, and what you wrote in it since the last save may be lost."
        }
        return unsent == 1 ? "If Farnsworth closes now, it stays in Drafts, unsent."
            : "If Farnsworth closes now, they stay in Drafts, unsent."
    }
}

/// Everything quitting waits for, all at once and within one deadline (`TerminationFlush`, which hands in
/// the app's own outbox and label queue). Here rather than in the delegate so it has tests.
///
/// The outbox and the label queue are on disk, so what does not go in time goes at the next launch and is
/// not asked about. A row a closing app left marked as sending is tried again then; if Gmail had already
/// sent it, its draft is gone and the second try finds nothing to send (`SendOutbox.flush`).
@MainActor
public enum QuitWork {
    public static func run(composing: OpenComposeWindows, pending: PendingCloseWork,
                           sendOutbox: (@MainActor @Sendable () async -> Void)?,
                           sendChanges: (@MainActor @Sendable () async -> Void)?,
                           deadline: Duration) async -> QuitRisk {
        // A window still sending joins the outbox only when its own Gmail calls return, so the outbox is
        // sent again after them. Two flushes cannot send one row twice: each claims it first.
        let sending = composing.isSending
        await Deadline.wait(deadline) {
            let settled = Task { await composing.settleForQuit() }
            let parts: [Task<Void, Never>] = [
                Task {
                    if let sendOutbox { await sendOutbox() }
                    await settled.value
                    if sending, let sendOutbox { await sendOutbox() }
                },
                Task { if let sendChanges { await sendChanges() } },
                Task { await pending.drain() },
            ]
            for part in parts { await part.value }
        }
        return composing.riskAtQuit
    }
}
