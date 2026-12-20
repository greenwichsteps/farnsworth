import Foundation

/// Every compose window open right now, for quitting (review 3-compose-send #7). The unsaved-changes
/// prompt hangs off `windowShouldClose`, which ⌘Q, logout, restart and an update's relaunch never call,
/// and the window's own save on disappear is not waited for. So quitting asked nothing and lost what
/// autosave had not written yet: the last 2 s of typing, up to 30 s with files attached (GRE-535), or
/// the whole message while saves were failing. `QuitWork` now settles each of these within the quit
/// deadline and says which did not make it, so `TerminationFlush` can ask.
///
/// A window that says "Sending…" counts too (review 2026-12-18, compose #1): until its Gmail calls
/// return there is no outbox row, so quitting dropped the message without a word.
@MainActor
public final class OpenComposeWindows {
    public static let shared = OpenComposeWindows()

    private struct Weak { weak var model: ComposeModel? }
    private var open: [ObjectIdentifier: Weak] = [:]
    /// The windows that were sending when quitting last began to wait. A Send that failed meanwhile is
    /// still a message the person believes went, so it is reported even once its text is in Drafts.
    private var sendingAtQuit: [ComposeModel] = []

    public init() {}

    public func opened(_ model: ComposeModel) { open[ObjectIdentifier(model)] = Weak(model: model) }
    /// A window closed while it was sending stays known until that send ends: Escape closes it at once,
    /// but the send goes on.
    public func closed(_ model: ComposeModel) {
        guard !model.isSendUnsettled else { return }
        open[ObjectIdentifier(model)] = nil
    }

    private var models: [ComposeModel] { open.values.compactMap(\.model) }

    /// Whether quitting has anything to wait for here: a send under way, or text Gmail does not hold.
    public var needsSaving: Bool { isSending || models.contains(where: \.hasUnsavedWork) }

    var isSending: Bool { models.contains(where: \.isSendUnsettled) }

    /// Waits for every send under way, and saves every window Gmail does not hold, all at once. The
    /// caller bounds the wait, then asks `riskAtQuit`.
    func settleForQuit() async {
        sendingAtQuit = models.filter(\.isSendUnsettled)
        let work = models.map { model in
            Task {
                await model.waitForSendToSettle()
                if model.hasUnsavedWork { await model.saveDraftWaitingForMove() }
            }
        }
        for task in work { await task.value }
    }

    /// What would be lost or left unsent if the app closed now. Read from the windows themselves rather
    /// than from how the wait ended, so a save that landed at the last moment is not reported.
    var riskAtQuit: QuitRisk {
        var unsent = sendingAtQuit
        for model in models where model.isSendUnsettled && !unsent.contains(where: { $0 === model }) {
            unsent.append(model)
        }
        unsent.removeAll(where: \.isSendCommittedAndSettled)
        sendingAtQuit = []
        var risk = QuitRisk()
        risk.unsent = unsent.count
        risk.unsentTextAtRisk = unsent.contains { $0.isSendUnsettled || $0.hasUnsavedWork }
        risk.unsaved = models.count { model in
            model.hasUnsavedWork && !unsent.contains(where: { $0 === model })
        }
        return risk
    }
}
