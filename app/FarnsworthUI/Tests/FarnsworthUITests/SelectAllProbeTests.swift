import XCTest
import SwiftUI
import AppKit
import MailStore
@testable import FarnsworthUI

/// Select All in the message list, which turns out to need no code of ours.
///
/// `parity-map.md` recorded select-all as absent, and that claim came from grepping the source for a
/// `selectAll` symbol — which would find nothing whether the behaviour existed or not. It exists:
/// `MailListView` binds a `Set<MailTarget>` selection, SwiftUI backs that with a real `NSTableView`,
/// and AppKit's `selectAll(_:)` reaches it through the responder chain. The binding then propagates
/// the whole selection into `MailboxCoordinator`, where every bulk action already reads it.
///
/// **So this is a test, not a feature.** It was written as a probe before building anything, because
/// claiming ⌘A on the menu bar would have put a SECOND claimant on a key AppKit already routes, and
/// this repo's own rule is that two claimants make one silently dead (GRE-440). What it pins now is
/// the chain that makes it work: the List is table-backed, and a table-wide selection reaches the
/// coordinator. Either half breaking would make Select All die silently.
@MainActor
final class SelectAllTests: XCTestCase {
    private func store() async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertLabels([Label(id: "INBOX", name: "INBOX", type: "system")])
        for i in 1...4 {
            try await s.upsertThreads([Thread(id: "t\(i)")])
            try await s.upsertMessages([Message(id: "m\(i)", threadId: "t\(i)", sender: "a@x.com",
                                                subject: "S\(i)", snippet: "hi",
                                                internalDate: Date(timeIntervalSince1970: TimeInterval(i)))])
            try await s.upsertMessageLabels([MessageLabel(messageId: "m\(i)", labelId: "INBOX")])
        }
        return s
    }

    func testSelectAllReachesTheCoordinatorThroughTheResponderChain() async throws {
        let c = MailboxCoordinator(store: try await store())
        await c.start()
        await c.select(item: .systemLabel(id: "INBOX", name: "Inbox"))
        XCTAssertEqual(c.list.rows.count, 4, "nothing to select, so this would prove nothing")
        XCTAssertTrue(c.selectedTargets.isEmpty)

        let host = NSHostingView(rootView: ListProbe(coordinator: c))
        host.frame = NSRect(x: 0, y: 0, width: 420, height: 400)
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()

        let table = try XCTUnwrap(Self.firstTableView(in: host),
                                  "the List is no longer table-backed, so Select All has no route")
        XCTAssertEqual(table.numberOfRows, 4)
        XCTAssertTrue(table.responds(to: #selector(NSResponder.selectAll(_:))))

        table.selectAll(nil)          // exactly what Edit > Select All sends down the chain
        XCTAssertEqual(table.selectedRowIndexes.count, 4)
        try? await Task.sleep(for: .milliseconds(200))   // the binding writes back on the next pass

        XCTAssertEqual(c.selectedTargets.count, 4,
                       "the table selected every row but the coordinator never heard about it, so "
                           + "every bulk action would still act on nothing")
    }

    /// What the menu item itself does is deliberately NOT asserted here: a headless test has no key
    /// window, so `NSApp.sendAction(…, to: nil, …)` returns false for reasons that say nothing about
    /// the app. Whether Edit > Select All is present is one look at the menu bar, and it is on the
    /// live-verify list.
    func testTheMenuRouteIsNotWhatThisTestCovers() {
        XCTAssertFalse(NSApp.sendAction(#selector(NSResponder.selectAll(_:)), to: nil, from: nil),
                       "if this ever starts passing headlessly, the menu route became testable")
    }

    private static func firstTableView(in view: NSView) -> NSTableView? {
        if let t = view as? NSTableView { return t }
        for sub in view.subviews {
            if let found = firstTableView(in: sub) { return found }
        }
        return nil
    }

    private struct ListProbe: View {
        let coordinator: MailboxCoordinator
        @FocusState private var pane: MailboxPane?
        var body: some View {
            MailListView(coordinator: coordinator, focusedPane: $pane)
                .environment(\.palette, .light)
                .frame(width: 420, height: 400)
        }
    }
}
