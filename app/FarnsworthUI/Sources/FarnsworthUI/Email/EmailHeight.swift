import CoreGraphics

/// The pane height reported for one email, clamped (GRE-188 Task 7, ruling T7-2).
///
/// The height comes from `document.body.scrollHeight` of untrusted sender HTML, so it is an input a
/// hostile email chooses. It is measured twice now, at document end and again once the load finishes,
/// and both writers go through here so one floor and one ceiling cover every path. Without a ceiling
/// a message could claim an arbitrary height and push the rest of the conversation out of reach.
///
/// The ceiling was 1,000,000 points, about 10,000 screens, which left most of that pushing available.
/// The final security review lowered it to 50,000, still far taller than any real message.
enum EmailHeight {
    static let minimum: Double = 24
    static let maximum: Double = 50_000

    /// Only `NaN` needs special handling, and it needs it: `max(.nan, 24)` returns `.nan`, so a clamp
    /// written the obvious way passes it straight into the layout. The infinities clamp on their own,
    /// positive to the ceiling and negative to the floor, which is what they should mean here.
    static func clamped(_ raw: Double) -> CGFloat {
        guard !raw.isNaN else { return CGFloat(minimum) }
        return CGFloat(min(max(raw, minimum), maximum))
    }
}
