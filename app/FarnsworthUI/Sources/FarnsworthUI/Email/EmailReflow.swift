import CoreGraphics

/// When a resized email web view has to be measured again (GRE-265).
///
/// Each message is rendered at its CONTENT height, measured once when the document ends and again
/// when the load finishes (GRE-188). Nothing measured it after that, so every later change to the
/// pane's WIDTH left the frame describing a layout the email no longer has: narrower reflows the text
/// taller and the surplus is unreachable, because `PaneScrollingWebView` hands vertical scrolling to
/// the conversation, so the bottom of the message is simply gone. Wider leaves a blank band under it.
///
/// This is not an exotic case. The sidebar auto-collapses at 760 and expands at 820 (GRE-432),
/// handing roughly 220 points to the content columns without the window moving at all.
///
/// Pure and separate, like `EmailScrollRouting`, because the rule is the whole of the work: the
/// mechanism is three lines of AppKit and the decision is where this can go wrong.
struct EmailReflow {
    /// The width the current height was measured at. Nil until the view has a real width.
    private var measuredAt: CGFloat?

    /// A width change smaller than this is not a reflow. The pane's width comes from a split view and
    /// lands on fractional points, so a bare inequality would re-measure on jitter that moves no text.
    static let threshold: CGFloat = 1

    /// Call on every frame change. True means the content must be measured again.
    ///
    /// **It reads the width and NEVER the height, and that is the load-bearing part.** The height is
    /// this type's own OUTPUT: a measurement sets it, SwiftUI applies it to the frame, and the frame
    /// change arrives back here. Anything that treated a height change as a reason to measure would
    /// measure forever. Width is the only true input, so the loop cannot form.
    mutating func needsMeasure(atWidth width: CGFloat) -> Bool {
        // Zero or negative is a view that has not been laid out yet, where `document.body.scrollHeight`
        // describes a collapsed body rather than the email. The load's own two measurements cover the
        // first real layout, so there is nothing to do but record it.
        guard width > 0 else { return false }
        guard let previous = measuredAt else { measuredAt = width; return false }
        guard abs(width - previous) >= Self.threshold else { return false }
        // Recorded only when it triggers, so a run of sub-threshold changes still adds up to one:
        // recording every width would let the view drift any distance a half point at a time.
        measuredAt = width
        return true
    }
}
