import SwiftUI

/// Lays subviews out left to right, wrapping to a new line when the next one does not fit (GRE-447).
/// Used for the subject followed by its label chips: a short subject keeps its chips on the same line,
/// a long one wraps and pushes them below, the way both references behave.
struct FlowLayout: Layout {
    var spacing: CGFloat = Space.s2
    var lineSpacing: CGFloat = Space.s1
    /// The last subview sits at the right end of the last line rather than after the one before it:
    /// Expand/Collapse All after the subject and its chips (founder, 2026-12-05).
    var pinsLast = false

    /// Which subviews go on which line, given each one's width. Pure, so the wrapping is tested without
    /// rendering. An item wider than the line gets a line of its own.
    static func rows(widths: [CGFloat], maxWidth: CGFloat, spacing: CGFloat) -> [[Int]] {
        var rows: [[Int]] = []
        var current: [Int] = []
        var used: CGFloat = 0
        for (index, width) in widths.enumerated() {
            let needed = current.isEmpty ? width : used + spacing + width
            if !current.isEmpty && needed > maxWidth {
                rows.append(current)
                current = [index]
                used = width
            } else {
                current.append(index)
                used = needed
            }
        }
        if !current.isEmpty { rows.append(current) }
        return rows
    }

    /// Each subview's x on its line, given each one's width. Pure, as `rows` is.
    static func xPositions(widths: [CGFloat], maxWidth: CGFloat, spacing: CGFloat, pinsLast: Bool) -> [CGFloat] {
        var xs = [CGFloat](repeating: 0, count: widths.count)
        for row in rows(widths: widths, maxWidth: maxWidth, spacing: spacing) {
            var x: CGFloat = 0
            for index in row {
                xs[index] = x
                x += widths[index] + spacing
            }
        }
        if pinsLast, let last = widths.indices.last, maxWidth.isFinite {
            xs[last] = max(xs[last], maxWidth - widths[last])
        }
        return xs
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        let sizes = measure(subviews, maxWidth: maxWidth)
        let rows = Self.rows(widths: sizes.map(\.width), maxWidth: maxWidth, spacing: spacing)
        var height: CGFloat = 0
        var widest: CGFloat = 0
        for (lineIndex, row) in rows.enumerated() {
            height += (lineIndex > 0 ? lineSpacing : 0) + (row.map { sizes[$0].height }.max() ?? 0)
            let lineWidth = row.reduce(CGFloat(0)) { $0 + sizes[$1].width } + spacing * CGFloat(max(row.count - 1, 0))
            widest = max(widest, lineWidth)
        }
        return CGSize(width: proposal.width ?? widest, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let sizes = measure(subviews, maxWidth: bounds.width)
        let widths = sizes.map(\.width)
        let xs = Self.xPositions(widths: widths, maxWidth: bounds.width, spacing: spacing, pinsLast: pinsLast)
        var y = bounds.minY
        for row in Self.rows(widths: widths, maxWidth: bounds.width, spacing: spacing) {
            let lineHeight = row.map { sizes[$0].height }.max() ?? 0
            for index in row {
                subviews[index].place(at: CGPoint(x: bounds.minX + xs[index], y: y + (lineHeight - sizes[index].height) / 2),
                                      anchor: .topLeading, proposal: ProposedViewSize(sizes[index]))
            }
            y += lineHeight + lineSpacing
        }
    }

    /// Each subview at its ideal size, capped to the line width so a long subject wraps inside its own
    /// line instead of overflowing it.
    private func measure(_ subviews: Subviews, maxWidth: CGFloat) -> [CGSize] {
        subviews.map { view in
            let ideal = view.sizeThatFits(.unspecified)
            guard ideal.width > maxWidth else { return ideal }
            return view.sizeThatFits(ProposedViewSize(width: maxWidth, height: nil))
        }
    }
}
