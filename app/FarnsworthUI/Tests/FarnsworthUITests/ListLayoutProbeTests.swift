import XCTest
import SwiftUI
import AppKit
import MailStore
@testable import FarnsworthUI

/// The AppKit half of `ListLayoutProbe` against a real window.
///
/// What this can prove: the probe, attached to the real `MailListView`, finds the MESSAGE list's
/// `NSTableView` (not nil, and not the other `List` in the same window), and reads a sane height for
/// every visible row, with none flagged. What it cannot: a genuinely collapsed row, which no headless
/// condition has produced (`app/collapsed-row-investigation-findings.md`). Occlusion alone is not it:
/// a test process's windows ARE occluded while the display sleeps (measured 2026-09-25), and rows
/// inserted then still measured 73pt. So the heal path is exercised only in the founder's app, where
/// its log line reports whether it worked.
@MainActor
final class ListLayoutProbeTests: XCTestCase {
    /// `ListLayoutProbeView.onInspect` is `static`, so a test that sets it must clear it again or it
    /// leaks into whichever test runs next.
    ///
    /// `tearDown()` overrides `XCTestCase`'s own NONISOLATED signature, so the compiler cannot see that
    /// XCTest always calls it back on the main thread; `assumeIsolated` states that guarantee explicitly,
    /// the same way `ListLayoutProbeView` itself already does for its notification callbacks.
    override func tearDown() {
        MainActor.assumeIsolated { ListLayoutProbeView.onInspect = nil }
        super.tearDown()
    }

    /// A sidebar-shaped `List` beside the message list, so the window holds two tables and the lookup
    /// has to choose. Its row count differs from the message list's so a wrong pick is visible.
    private struct TwoListHost: View {
        let coordinator: MailboxCoordinator
        @FocusState private var focusedPane: MailboxPane?
        var body: some View {
            HStack(spacing: 0) {
                List(0 ..< 7, id: \.self) { Text("Mailbox \($0)") }
                    .frame(width: 180)
                MailListView(coordinator: coordinator, focusedPane: $focusedPane)
                    .frame(width: 360)
            }
        }
    }

    /// The message list alone, for the timing test below: no second table to disambiguate, so any
    /// inspection reported through `onInspect` is unambiguously the message list's own.
    private struct SingleListHost: View {
        let coordinator: MailboxCoordinator
        @FocusState private var focusedPane: MailboxPane?
        var body: some View { MailListView(coordinator: coordinator, focusedPane: $focusedPane) }
    }

    private func pump(_ seconds: TimeInterval) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    private func rows(_ count: Int) -> [MailRow] {
        (0 ..< count).map { i in
            MailRow(id: .thread("t\(i)"), threadID: "t\(i)",
                    participants: [Person(name: "Sender \(i)", address: "s\(i)@example.com")],
                    draftCount: 0, subject: "Subject \(i)", snippet: "Snippet \(i)", date: "10:42",
                    isUnread: i.isMultiple(of: 2), isStarred: false, isInInbox: true, chips: [],
                    messageCount: 1)
        }
    }

    private func findProbe(in view: NSView) -> ListLayoutProbeView? {
        if let probe = view as? ListLayoutProbeView { return probe }
        for sub in view.subviews { if let found = findProbe(in: sub) { return found } }
        return nil
    }

    func testTheProbeFindsTheMessageListsTableAndReadsItsRows() throws {
        let coordinator = MailboxCoordinator(store: try MailStore())
        coordinator.list.setRows(rows(4))

        let host = NSHostingView(rootView: TwoListHost(coordinator: coordinator)
            .environment(\.palette, Palette.light))
        host.frame = NSRect(x: 0, y: 0, width: 540, height: 500)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        window.orderFrontRegardless()
        host.layoutSubtreeIfNeeded()
        pump(0.3)
        host.layoutSubtreeIfNeeded()

        let probe = try XCTUnwrap(findProbe(in: host), "the message list must carry the probe")
        var tables: [NSTableView] = []
        func collect(_ v: NSView) { if let t = v as? NSTableView { tables.append(t) }; v.subviews.forEach(collect) }
        collect(host)
        XCTAssertGreaterThanOrEqual(tables.count, 2, "the fixture must put two tables in the window")

        let table = try XCTUnwrap(ListLayoutProbeView.table(for: probe), "the lookup found no table")
        XCTAssertEqual(table.numberOfRows, 4, "the lookup must pick the MESSAGE list's table, not the sidebar's")

        let inspection = try XCTUnwrap(probe.inspect(.rows))
        XCTAssertEqual(inspection.heights.count, 4, "all four rows fit, so all four are visible")
        XCTAssertEqual(inspection.flagged, [], "headless rows are measured, never collapsed")
        for h in inspection.heights {
            XCTAssertGreaterThan(h, 40, "a message row is several lines tall, not the one-line estimate (\(h))")
        }

        // A row arriving is a trigger: the lookup still finds the table once the rows change.
        coordinator.list.setRows(rows(5))
        pump(0.3)
        XCTAssertEqual(ListLayoutProbeView.table(for: probe)?.numberOfRows, 5)
    }

    /// The review's timing question, pinned: `rowIDsDidChange` -> `schedule(_:)` defers `inspect(.rows)`
    /// to the NEXT main-queue turn specifically so AppKit's own layout pass -- which measures a newly
    /// inserted row's real height -- runs FIRST. If that ordering were backwards, every arrival would
    /// read the new row at its one-line ESTIMATE, get flagged as "collapsed", logged at `.error`, and
    /// "healed" a turn later: a permanent false-positive pair on the exact event this probe exists to
    /// catch genuinely. Driven through `coordinator.list.setRows(...)`, never a direct `probe.inspect()`
    /// call -- a direct call proves nothing about the SCHEDULING, only that `inspect` itself is correct
    /// once invoked. A row is PREPENDED and a row APPENDED in the same update: a new email is
    /// newest-first at the top, and this also exercises index shifting at both ends of the visible range,
    /// which a single append at the tail would not.
    func testTheScheduledInspectionAfterRowsArriveFindsNoFalseCollapse() throws {
        let coordinator = MailboxCoordinator(store: try MailStore())
        coordinator.list.setRows(rows(4))

        let host = NSHostingView(rootView: SingleListHost(coordinator: coordinator)
            .environment(\.palette, Palette.light))
        host.frame = NSRect(x: 0, y: 0, width: 360, height: 600)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        window.orderFrontRegardless()
        host.layoutSubtreeIfNeeded()
        pump(0.3)
        host.layoutSubtreeIfNeeded()
        pump(0.1)   // let the initial rows(4) trigger's own scheduled inspection drain before the hook attaches

        final class Box: @unchecked Sendable { var inspections: [ListLayoutProbeView.Inspection] = [] }
        let box = Box()
        ListLayoutProbeView.onInspect = { box.inspections.append($0) }

        var arrived = rows(4)
        arrived.insert(MailRow(id: .thread("prepended"), threadID: "prepended",
                               participants: [Person(name: "New", address: "new@example.com")],
                               draftCount: 0, subject: "New arrival", snippet: "just in", date: "10:43",
                               isUnread: true, isStarred: false, isInInbox: true, chips: [],
                               messageCount: 1), at: 0)
        arrived.append(MailRow(id: .thread("appended"), threadID: "appended",
                               participants: [Person(name: "Old", address: "old@example.com")],
                               draftCount: 0, subject: "Older still", snippet: "catching up", date: "09:00",
                               isUnread: false, isStarred: false, isInInbox: true, chips: [],
                               messageCount: 1))
        coordinator.list.setRows(arrived)
        // No `layoutSubtreeIfNeeded()` here (scoped re-review, measured): the natural run-loop order --
        // this write, then SwiftUI's own update inside the `pump` below, then the scheduled inspection --
        // already lets the probe see all six rows at their real height (measured: 73.0pt each) without
        // forcing anything, and the mutation below still catches a broken ordering just as well.
        //
        // AppKit's "reentrant operation in its NSTableView delegate" warning prints here, and it is
        // caused by THIS update's shape, not by a prepend as such: one update inserting rows in separate
        // places, one of them at the end of the list (prepend+append, middle+append). A plain prepend,
        // which is what a new email is, is silent, and so are two contiguous inserts. The stack (lldb,
        // 2026-09-25) is AppKit's row-height cache re-entering itself: `_cacheRowSpansInRange` resizes
        // the table, which totals the rows and tries to cache the SECOND uncached range from inside the
        // first. No app frame and no SwiftUI delegate callback is on it. It never coincided with a
        // collapsed row across ~2,400 randomized updates (`app/collapsed-row-investigation-findings.md`).
        // The fixture does not depend on the warning: it asserts the scheduled inspection sees real
        // heights, which holds for either update shape.
        pump(0.3)
        pump(0.1)

        XCTAssertFalse(box.inspections.isEmpty, "the rows trigger must have scheduled and run an inspection")
        let after = try XCTUnwrap(box.inspections.last)
        XCTAssertEqual(after.flagged, [], "a genuine arrival must never be flagged as collapsed")
        XCTAssertEqual(after.heights.count, 6, "all six rows fit in a 600pt window, so all six must be visible")
        for h in after.heights {
            XCTAssertGreaterThan(h, 40, "every visible row, including the two new arrivals, must already "
                                 + "be measured at its real height by the time the scheduled inspection "
                                 + "runs (\(h))")
        }
    }

    /// The choice rule on its own: the largest overlap wins, and a table that does not overlap at all
    /// is never chosen.
    func testBestTableIsTheLargestOverlapAndNeverANonOverlappingOne() {
        let sidebar = NSTableView(), messages = NSTableView()
        let probe = NSRect(x: 200, y: 0, width: 300, height: 400)
        let chosen = ListLayoutProbeView.bestTable(
            among: [(sidebar, NSRect(x: 0, y: 0, width: 200, height: 400)),
                    (messages, NSRect(x: 200, y: 0, width: 300, height: 400))],
            overlapping: probe)
        XCTAssertTrue(chosen === messages)
        XCTAssertNil(ListLayoutProbeView.bestTable(
            among: [(sidebar, NSRect(x: 0, y: 0, width: 200, height: 400))], overlapping: probe))
    }
    /// The still-collapsed line's view report: frames per row, and an explicit `none` for a row view
    /// or content view that does not exist, so "no view" is never confused with a zero frame.
    func testTheStillCollapsedViewReportNamesFramesAndAbsentViews() {
        let line = ListLayoutProbeView.format([
            .init(row: 0, rowView: NSRect(x: 0, y: 10, width: 340, height: 24),
                  content: NSRect(x: 0, y: 0, width: 340, height: 73)),
            .init(row: 3, rowView: nil, content: nil),
            .init(row: 5, rowView: NSRect(x: 0, y: 400, width: 340, height: 73), content: nil),
        ])
        XCTAssertEqual(line, "0:rowview=(0.0,10.0,340.0,24.0) content=(0.0,0.0,340.0,73.0) "
                           + "3:rowview=none content=none "
                           + "5:rowview=(0.0,400.0,340.0,73.0) content=none")
    }
}
