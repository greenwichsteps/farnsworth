import AppKit

/// Where a scroll-wheel event over an email goes (GRE-447 live-verify, rulings R15, R16, R19).
///
/// The web view is sized to its content height, so it never needs to scroll vertically; the
/// conversation pane does. A wide newsletter can still overflow sideways in a narrow pane, so
/// horizontal-dominant scrolling stays in the web view.
///
/// A scroll GESTURE is routed as a whole, not decided event by event (R19): a trackpad swipe's
/// early events are small and noisy, and one whose delta ratio briefly crosses 1:1 mid-stream would
/// otherwise split a single gesture's phase sequence between the pane's scroll view and the web
/// view. `forwardsToPane` is `mutating` on a value type so the caller (`PaneScrollingWebView`) can
/// hold one instance across events and remember the current gesture's decision.
///
/// A locked decision is never explicitly cleared at `.ended`/`.cancelled` or at the end of momentum
/// (the simpler of the two robust options this ruling considered): the next `.began`/`.mayBegin`
/// always overwrites it before anything reads it again, so a decision left over between gestures is
/// harmless.
struct EmailScrollRouting {
    /// The current gesture's decision, once locked. `nil` before the first event carrying a
    /// non-zero delta: a `.mayBegin`/`.began` pair commonly reports (0, 0), and locking on that
    /// would pin the gesture to a tie rather than to where it actually points.
    private var decision: Bool?

    init() {}

    /// True when the event belongs to the pane.
    ///
    /// - `.began`/`.mayBegin` starts a new gesture and forgets any previous decision.
    /// - Every other gesture-phase event (`.changed`, `.stationary`, `.ended`, `.cancelled`) and
    ///   every momentum event (non-empty `momentumPhase`) uses the remembered decision once one is
    ///   locked, regardless of what its own deltas say.
    /// - While no decision is locked yet -- the gesture has not started, or its start was all
    ///   zero -- the first event with a non-zero delta decides with `abs(deltaY) >= abs(deltaX)`
    ///   and locks; a zero-delta event in that state is forwarded without locking (a tie goes to
    ///   the pane, matching R15's phase/momentum boundary events).
    /// - A plain mouse wheel event (`phase` and `momentumPhase` both empty) is decided per event by
    ///   the same comparison and never reads or writes the remembered gesture decision.
    mutating func forwardsToPane(
        phase: NSEvent.Phase, momentumPhase: NSEvent.Phase, deltaX: CGFloat, deltaY: CGFloat
    ) -> Bool {
        guard !phase.isEmpty || !momentumPhase.isEmpty else {
            return abs(deltaY) >= abs(deltaX)   // plain wheel: per event, remembered decision untouched
        }
        if phase.contains(.began) || phase.contains(.mayBegin) {
            decision = nil   // a new gesture forgets whatever the last one decided
        }
        if let decision {
            return decision
        }
        guard deltaX != 0 || deltaY != 0 else {
            return true   // awaiting the first non-zero delta to lock on; a tie goes to the pane
        }
        let locked = abs(deltaY) >= abs(deltaX)
        decision = locked
        return locked
    }
}
