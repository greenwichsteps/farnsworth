import XCTest
import MailStore
@testable import FarnsworthUI

/// `keyCommand` must offer exactly what the menu offers, and call exactly what the menu calls.
@MainActor
final class KeyCommandTests: XCTestCase {
    private func inbox(_ n: Int = 4, label: String = "INBOX") async throws -> MailboxCoordinator {
        let s = try MailStore()
        try await s.upsertLabels([Label(id: "INBOX", name: "INBOX", type: "system"),
                                  Label(id: "SENT", name: "SENT", type: "system"),
                                  Label(id: "TRASH", name: "TRASH", type: "system"),
                                  Label(id: "SPAM", name: "SPAM", type: "system"),
                                  Label(id: "UNREAD", name: "UNREAD", type: "system")])
        for i in 1...n {
            try await s.upsertThreads([Thread(id: "t\(i)")])
            try await s.upsertMessages([Message(id: "m\(i)", threadId: "t\(i)", sender: "a@x.com",
                                                subject: "S\(i)", snippet: "hi",
                                                internalDate: Date(timeIntervalSince1970: TimeInterval(i)))])
            try await s.upsertMessageLabels([MessageLabel(messageId: "m\(i)", labelId: label)])
        }
        let c = MailboxCoordinator(store: s)
        await c.start()
        await c.select(item: .systemLabel(id: label, name: label.capitalized))
        return c
    }

    func testNothingSelectedOffersNoMailAction() async throws {
        let c = try await inbox()
        for a: KeyAction in [.archive, .trash, .spam, .toggleStar, .markRead, .markUnread,
                             .markImportant, .markNotImportant, .moveTo, .reply, .replyAll, .forward] {
            XCTAssertNil(c.keyCommand(a), "\(a)")
        }
        XCTAssertNotNil(c.keyCommand(.search))
    }

    func testWindowLevelActionsAreNotTheCoordinators() async throws {
        let c = try await inbox()
        await c.select(c.list.rows[0].id)
        for a: KeyAction in [.next, .previous, .undo] { XCTAssertNil(c.keyCommand(a), "\(a)") }
    }

    /// `e` does what Archive does, including opening the next row (next-after-archive).
    func testArchiveArchivesAndOpensTheNextRow() async throws {
        let c = try await inbox()
        let first = c.list.rows[0].id, second = c.list.rows[1].id
        await c.select(first)
        let command = try XCTUnwrap(c.keyCommand(.archive))
        await command()
        XCTAssertFalse(c.list.rows.map(\.id).contains(first))
        XCTAssertEqual(c.selectedTarget, second)
    }

    /// Archive is "remove INBOX": unavailable in Sent, exactly as the menu item is disabled there.
    func testArchiveIsUnavailableOutsideTheInbox() async throws {
        let c = try await inbox(label: "SENT")
        await c.select(c.list.rows[0].id)
        XCTAssertNil(c.keyCommand(.archive))
        XCTAssertNotNil(c.keyCommand(.trash))
    }

    /// `#` in the Trash is Put Back, as the menu's caption says there (GRE-481).
    func testTrashInTheTrashPutsBack() async throws {
        let c = try await inbox(label: "TRASH")
        let target = c.list.rows[0].id
        await c.select(target)
        let command = try XCTUnwrap(c.keyCommand(.trash))
        await command()
        XCTAssertFalse(c.list.rows.map(\.id).contains(target), "put back leaves the Trash")
    }

    /// `!` in Spam is Not Spam, as the menu's caption says there: the row leaves Spam (ledger T4).
    func testSpamInSpamIsNotSpam() async throws {
        let c = try await inbox(label: "SPAM")
        let target = c.list.rows[0].id
        await c.select(target)
        let command = try XCTUnwrap(c.keyCommand(.spam))
        await command()
        XCTAssertFalse(c.list.rows.map(\.id).contains(target), "not spam leaves Spam")
    }

    /// ⇧I and ⇧U are ABSOLUTE, not the menu's toggle.
    func testMarkReadAndUnreadAreAbsolute() async throws {
        let c = try await inbox()
        let target = c.list.rows[0].id
        await c.select(target)
        await (try XCTUnwrap(c.keyCommand(.markUnread)))()
        await (try XCTUnwrap(c.keyCommand(.markUnread)))()
        XCTAssertTrue(c.list.rows.first { $0.id == target }?.isUnread == true, "twice unread is still unread")
        await (try XCTUnwrap(c.keyCommand(.markRead)))()
        XCTAssertTrue(c.list.rows.first { $0.id == target }?.isUnread == false)
    }

    func testMoveToRaisesARequestOnlyWhereMoveToIsOffered() async throws {
        let c = try await inbox()
        await c.select(c.list.rows[0].id)
        let before = c.moveToRequests
        await (try XCTUnwrap(c.keyCommand(.moveTo)))()
        XCTAssertEqual(c.moveToRequests, before + 1)

        let sent = try await inbox(label: "SENT")
        await sent.select(sent.list.rows[0].id)
        XCTAssertNil(sent.keyCommand(.moveTo), "Move to is hidden in Sent (GRE-392)")
    }

    func testShortcutsAndBackToListRaiseRequests() async throws {
        let c = try await inbox()
        let shortcuts = c.shortcutsWindowRequests, list = c.listFocusRequests
        await (try XCTUnwrap(c.keyCommand(.showShortcuts)))()
        await (try XCTUnwrap(c.keyCommand(.backToList)))()
        XCTAssertEqual(c.shortcutsWindowRequests, shortcuts + 1)
        XCTAssertEqual(c.listFocusRequests, list + 1)
    }

    /// j/k fallback when the router has no list table to send an arrow to: clamped, no wrap.
    func testSelectAdjacentMovesAndClamps() async throws {
        let c = try await inbox(3)
        let ids = c.list.rows.map(\.id)
        let movedFromNothing = await c.selectAdjacent(1)
        XCTAssertTrue(movedFromNothing)
        XCTAssertEqual(c.selectedTarget, ids[0], "nothing selected: the first row")
        _ = await c.selectAdjacent(1)
        XCTAssertEqual(c.selectedTarget, ids[1])
        _ = await c.selectAdjacent(1)
        let pastTheEnd = await c.selectAdjacent(1)
        XCTAssertFalse(pastTheEnd)
        XCTAssertEqual(c.selectedTarget, ids[2])
        _ = await c.selectAdjacent(-1)
        XCTAssertEqual(c.selectedTarget, ids[1])
    }
}
