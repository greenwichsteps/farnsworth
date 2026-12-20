import SwiftUI
import AppKit
import os

/// Detects, logs and heals a message-list row that has rendered COLLAPSED to one line.
///
/// The defect, as the founder reported it (2026-09-25): a newly arrived row sometimes draws at about
/// the one-line estimate (~24pt) instead of its real ~73pt, so its divider sits right under the sender
/// line and the next row starts there. It happens to mail that arrives while the mailbox window is in
/// the BACKGROUND (for instance behind Settings). A window RESIZE fixes it; switching mailbox and back
/// fixes it; CLICKING the row does NOT. No headless probe has reproduced it, because a test process's
/// windows are never occluded, and a 2026-09-23 fix reordering the awaits in `syncNow` did not hold.
/// The working inference (NOT a verified fact): the SwiftUI `List` is an `NSTableView`, and a row
/// inserted while the window is occluded keeps its estimated height until something forces a
/// re-measure.
///
/// So this probe is instrumentation first and a fix second. On three triggers only (the list's row
/// ids change; the window's occlusion state changes; the window becomes key) it reads the heights of
/// the table's VISIBLE rows and runs `CollapsedRowDetector`. Nothing polls and nothing runs on a timer.
/// A flagged row is logged at `.error` with the window's state, then healed with
/// `noteHeightOfRows(withIndexesChanged:)`, and the heights are read again one main-queue turn later
/// and logged as healed (`.notice`) or still collapsed (`.error`). Whether that call heals the row is
/// itself unverified: the "after" line is how the next occurrence answers it.
///
/// Only indexes and heights are logged, never anything about the mail. Read the log with:
///
///     log show --last 1h --style compact --predicate 'subsystem == "com.greenwichsteps.farnsworth" AND category == "list-layout"'
///
/// Add `--debug` to include the per-inspection `.debug` lines (trigger, visible count, heights),
/// which the unified log does not persist by default.
struct ListLayoutProbe: NSViewRepresentable {
    /// The list's row identities, so an arrival, a removal or a reorder is a trigger.
    let rowIDs: [MailTarget]

    func makeNSView(context: Context) -> ListLayoutProbeView { ListLayoutProbeView() }

    func updateNSView(_ view: ListLayoutProbeView, context: Context) {
        view.rowIDsDidChange(rowIDs)
    }

    static func dismantleNSView(_ view: ListLayoutProbeView, coordinator: ()) {
        view.stopObserving()
    }
}

/// The AppKit half of `ListLayoutProbe`. Draws nothing and takes no events.
final class ListLayoutProbeView: NSView {
    enum Trigger: String {
        case rows, occlusion, becameKey
    }

    /// What one inspection saw. Returned so the integration test can check the lookup and the reading
    /// against a real window; production ignores it.
    struct Inspection {
        let firstRow: Int
        let heights: [CGFloat]
        let flagged: [Int]   // table row indexes, not offsets into `heights`
    }

    private static let log = Logger(subsystem: "com.greenwichsteps.farnsworth", category: "list-layout")

    private var lastRowIDs: [MailTarget]?
    private var scheduledTrigger: Trigger?
    private var observers: [NSObjectProtocol] = []
    private weak var observedWindow: NSWindow?

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    // MARK: Triggers

    func rowIDsDidChange(_ ids: [MailTarget]) {
        guard ids != lastRowIDs else { return }
        lastRowIDs = ids
        schedule(.rows)
    }

    /// Runs the inspection on the next main-queue turn, after the layout pass the change caused.
    /// Several changes in one turn coalesce into one inspection.
    private func schedule(_ trigger: Trigger) {
        guard scheduledTrigger == nil else { return }
        scheduledTrigger = trigger
        DispatchQueue.main.async { [weak self] in
            guard let self, let trigger = self.scheduledTrigger else { return }
            self.scheduledTrigger = nil
            self.inspect(trigger)
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window !== observedWindow else { return }
        stopObserving()
        guard let window else { return }
        observedWindow = window
        let center = NotificationCenter.default
        for (name, trigger) in [(NSWindow.didChangeOcclusionStateNotification, Trigger.occlusion),
                                (NSWindow.didBecomeKeyNotification, Trigger.becameKey)] {
            // Both are posted on the main thread; `queue: .main` makes that a guarantee rather than an
            // observation, which is what `assumeIsolated` relies on.
            observers.append(center.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.schedule(trigger) }
            })
        }
    }

    func stopObserving() {
        observers.forEach(NotificationCenter.default.removeObserver)
        observers.removeAll()
        observedWindow = nil
    }

    // MARK: Inspection

    /// Test-only seam, fired with the result of EVERY `inspect(_:)` call, scheduled or manual.
    ///
    /// `ListLayoutProbeTests` uses it to observe the SCHEDULED rows-trigger inspection that
    /// `rowIDsDidChange` -> `schedule(_:)` runs on the next main-queue turn, without calling `inspect`
    /// directly -- a direct call would say nothing about the SCHEDULING itself, which is the reviewer's
    /// actual question: does the scheduled read happen after AppKit has already measured the new rows'
    /// real heights, or could it read the one-line estimate and falsely flag (then "heal") every
    /// arrival? `static` because the view is constructed fresh per `NSHostingView`/`updateNSView` pass
    /// and a test cannot hold a reference to the one AppKit actually built; reset it in `tearDown`, or
    /// it leaks into whichever test runs next.
    static var onInspect: ((Inspection) -> Void)?

    @discardableResult
    func inspect(_ trigger: Trigger) -> Inspection? {
        guard let window, let table = Self.table(for: self) else {
            Self.log.debug("\(trigger.rawValue, privacy: .public): no message table found")
            return nil
        }
        let visible = table.rows(in: table.visibleRect)
        guard visible.location != NSNotFound, visible.length > 0 else { return nil }
        let rows = Array(visible.location ..< visible.location + visible.length)
        let heights = rows.map { table.rect(ofRow: $0).height }
        Self.log.debug("""
            \(trigger.rawValue, privacy: .public): \(rows.count, privacy: .public) visible \
            from \(visible.location, privacy: .public), heights \(Self.format(heights), privacy: .public)
            """)
        let flagged = CollapsedRowDetector.collapsed(heights: heights).map { rows[$0] }
        let result = Inspection(firstRow: visible.location, heights: heights, flagged: flagged)
        Self.onInspect?(result)
        guard !flagged.isEmpty else { return result }

        let median = CollapsedRowDetector.median(heights)
        let flaggedHeights = flagged.map { table.rect(ofRow: $0).height }
        Self.log.error("""
            collapsed rows on \(trigger.rawValue, privacy: .public): \
            window visible=\(window.isVisible, privacy: .public) \
            occluded=\(!window.occlusionState.contains(.visible), privacy: .public) \
            key=\(window.isKeyWindow, privacy: .public); \
            rows \(flagged, privacy: .public) heights \(Self.format(flaggedHeights), privacy: .public) \
            median \(Self.format([median]), privacy: .public)
            """)

        table.noteHeightOfRows(withIndexesChanged: IndexSet(flagged))
        DispatchQueue.main.async { [weak table] in
            guard let table else { return }
            // The rows may have gone in the meantime; only read indexes that still exist.
            let still = flagged.filter { $0 < table.numberOfRows }
            let after = still.map { table.rect(ofRow: $0).height }
            if after.contains(where: { $0 < median * CollapsedRowDetector.threshold }) {
                // Only on this path: the cached height did not heal, so the next suspect is the row
                // VIEW (its frame, or its hosted content's) rather than the table's height cache.
                // `makeIfNecessary: false` reads what was laid out and never creates a view.
                let views = still.map { row -> RowViewFrames in
                    let rowView = table.rowView(atRow: row, makeIfNecessary: false)
                    return RowViewFrames(row: row, rowView: rowView?.frame,
                                         content: rowView?.subviews.first?.frame)
                }
                Self.log.error("""
                    still collapsed after re-measure: rows \(still, privacy: .public) \
                    heights \(Self.format(after), privacy: .public) \
                    views \(Self.format(views), privacy: .public)
                    """)
            } else {
                // `.notice`, not `.info`: the unified log keeps `.info` only in memory, so the first
                // field occurrence (2026-11-27) could not show whether it healed a day later.
                Self.log.notice("""
                    healed: rows \(still, privacy: .public) heights \(Self.format(after), privacy: .public)
                    """)
            }
        }
        return result
    }

    /// What the still-collapsed log line reports about one row's views. Frames only, never content.
    /// `rowView` is nil when the table holds no view for the row; `content` is nil when the row view
    /// has no subview (SwiftUI's hosted cell is its first).
    struct RowViewFrames: Equatable {
        let row: Int
        let rowView: NSRect?
        let content: NSRect?
    }

    /// `row:rowview=(x,y,w,h) content=(x,y,w,h)` per row, `none` for an absent view. Static and pure
    /// so the line's shape is testable without a collapsed row, which no test can produce.
    static func format(_ views: [RowViewFrames]) -> String {
        func rect(_ r: NSRect?) -> String {
            guard let r else { return "none" }
            return String(format: "(%.1f,%.1f,%.1f,%.1f)", Double(r.minX), Double(r.minY),
                          Double(r.width), Double(r.height))
        }
        return views.map { "\($0.row):rowview=\(rect($0.rowView)) content=\(rect($0.content))" }
            .joined(separator: " ")
    }

    private static func format(_ heights: [CGFloat]) -> String {
        heights.map { String(format: "%.1f", Double($0)) }.joined(separator: ",")
    }

    // MARK: Finding the message list's table

    /// The table view of the `List` this probe sits behind. The window holds more than one (the
    /// sidebar is a `List` too), so it is the table whose enclosing scroll view overlaps the probe's
    /// own frame the most, both in window coordinates. Nil when there is no window or no overlap.
    static func table(for probe: NSView) -> NSTableView? {
        guard let root = probe.window?.contentView else { return nil }
        let probeRect = probe.convert(probe.bounds, to: nil)
        var tables: [NSTableView] = []
        collectTables(in: root, into: &tables)
        return bestTable(among: tables.map { table in
            let frame = table.enclosingScrollView.map { $0.convert($0.bounds, to: nil) }
                ?? table.convert(table.bounds, to: nil)
            return (table, frame)
        }, overlapping: probeRect)
    }

    /// The candidate with the largest non-empty intersection with `rect`.
    static func bestTable(among candidates: [(NSTableView, NSRect)], overlapping rect: NSRect) -> NSTableView? {
        var best: (table: NSTableView, area: CGFloat)?
        for (table, frame) in candidates {
            let overlap = frame.intersection(rect)
            guard !overlap.isNull, !overlap.isEmpty else { continue }
            let area = overlap.width * overlap.height
            if area > (best?.area ?? 0) { best = (table, area) }
        }
        return best?.table
    }

    private static func collectTables(in view: NSView, into tables: inout [NSTableView]) {
        if let table = view as? NSTableView { tables.append(table) }
        for sub in view.subviews { collectTables(in: sub, into: &tables) }
    }
}
