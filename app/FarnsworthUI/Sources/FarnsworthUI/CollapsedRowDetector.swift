import CoreGraphics

/// Which of a run of visible list rows are measured far shorter than their neighbours.
///
/// The pure half of `ListLayoutProbe`. A message row that has kept the table view's one-line
/// ESTIMATED height (about 24pt) instead of its real measured height (about 73pt) is what the
/// founder sees as a collapsed row. Rows are compared against their own MEDIAN rather than a fixed
/// constant, so a Dynamic Type or density change moves the reference with them, and a legitimately
/// TALLER row is never flagged (only shortness counts).
enum CollapsedRowDetector {
    /// A row below this fraction of the median is collapsed. 24 / 73 is about 0.33, so 0.7 leaves a
    /// wide margin on both sides.
    static let threshold: CGFloat = 0.7

    /// Indexes into `heights` of the rows below `threshold` of the median. Empty for fewer than three
    /// rows, which have no meaningful median (two rows, one collapsed, average to a value that flags
    /// nothing or everything depending on rounding).
    static func collapsed(heights: [CGFloat]) -> [Int] {
        guard heights.count >= 3 else { return [] }
        let limit = median(heights) * threshold
        return heights.indices.filter { heights[$0] < limit }
    }

    /// The median; the mean of the middle two for an even count. 0 for an empty array.
    static func median(_ values: [CGFloat]) -> CGFloat {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        let mid = sorted.count / 2
        return sorted.count.isMultiple(of: 2) ? (sorted[mid - 1] + sorted[mid]) / 2 : sorted[mid]
    }
}
