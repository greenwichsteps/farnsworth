import XCTest
import SwiftUI
import MailStore
@testable import FarnsworthUI

/// GRE-194 (option a): hovering a list row offers Archive, Trash and Read/Unread in the date's place, for
/// THAT row, by the same availability rules the toolbar and the list's menu use.
@MainActor
final class RowHoverActionsTests: XCTestCase {
    actor NoFlush: MutationFlushing { func flush() async -> FlushOutcome { FlushOutcome() } }

    private func row(_ id: String = "t1", unread: Bool = true, inbox: Bool = true, trash: Bool = false) -> MailRow {
        MailRow(id: .thread(id), threadID: id, participants: [Person(name: "Ann", address: "a@x.com")],
                subject: "S", snippet: "s", date: "May 2", isUnread: unread, isStarred: false,
                isInInbox: inbox, chips: [], messageCount: 1, isInTrash: trash)
    }

    func testAnUnreadInboxRowOffersArchiveTrashAndMarkRead() {
        XCTAssertEqual(RowHoverActions.offered(row: row(), mailbox: .systemLabel(id: "INBOX", name: "Inbox")),
                       [.archive, .trash(.trash), .read(.read)])
    }

    func testARowInTrashOffersMoveBackAndNoArchive() {
        XCTAssertEqual(RowHoverActions.offered(row: row(unread: false, inbox: false, trash: true),
                                               mailbox: .systemLabel(id: "TRASH", name: "Trash")),
                       [.trash(.putBack), .read(.unread)])
    }

    /// The point of a hover action: it acts on the row under the pointer, not on the selected row.
    func testItActsOnTheHoveredRowNotTheSelection() async throws {
        let s = try MailStore()
        try await s.upsertLabels([Label(id: "INBOX", name: "INBOX", type: "system")])
        try await s.upsertThreads([Thread(id: "t1"), Thread(id: "t2")])
        try await s.upsertMessages([Message(id: "m1", threadId: "t1", sender: "a@x.com", subject: "One",
                                            internalDate: Date(timeIntervalSince1970: 2)),
                                    Message(id: "m2", threadId: "t2", sender: "b@x.com", subject: "Two",
                                            internalDate: Date(timeIntervalSince1970: 1))])
        try await s.upsertMessageLabels([MessageLabel(messageId: "m1", labelId: "INBOX"),
                                         MessageLabel(messageId: "m2", labelId: "INBOX")])
        let c = MailboxCoordinator(store: s, flush: NoFlush())
        await c.start()
        await c.select(.thread("t1"))
        await RowHoverActions.perform(.archive, on: .thread("t2"), coordinator: c)
        XCTAssertEqual(c.list.rows.map(\.threadID), ["t1"], "the hovered row left the Inbox; the selected one did not")
        XCTAssertEqual(c.selectedTarget, .thread("t1"))
    }

    /// Hovered, the row still fits the narrowest list column (the actions are wider than a short date).
    func testAHoveredRowStaysInsideTheNarrowestListColumn() throws {
        let c = MailboxCoordinator(store: try MailStore(), flush: NoFlush())
        let view = MailRowView(row: row(), coordinator: c, hoverOverride: true)
            .environment(\.palette, Palette.light)
        let width = MailboxColumns.listMin, slack: CGFloat = 300
        let framed = HStack(spacing: 0) { view.frame(width: width, alignment: .leading); Spacer(minLength: 0) }
            .frame(width: width + slack, alignment: .leading)
        let host = NSHostingView(rootView: framed)
        host.frame = NSRect(x: 0, y: 0, width: width + slack, height: max(host.fittingSize.height, 1))
        host.layoutSubtreeIfNeeded()
        let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        let from = Int((width + 2) * CGFloat(rep.pixelsWide) / host.bounds.width)
        var ink = 0
        for y in 0 ..< rep.pixelsHigh {
            for x in from ..< rep.pixelsWide where (rep.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.02 { ink += 1 }
        }
        XCTAssertEqual(ink, 0, "a hovered row drew outside a \(width) pt list column")
        if let out = ProcessInfo.processInfo.environment["FW_RENDER_DIR"],
           let png = rep.representation(using: .png, properties: [:]) {
            try png.write(to: URL(fileURLWithPath: out).appendingPathComponent("row-hover.png"))
        }
    }
}
