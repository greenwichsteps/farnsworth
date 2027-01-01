import XCTest
import Observation
@testable import FarnsworthUI
import MailStore

/// Open probe, 2026-12-30: every list row read the whole selection, so each arrow key re-drew every
/// visible row before the open could start. A row now reads its own flag (`selectionFlag(for:)`), which
/// changes only when that row's selection does.
@MainActor
final class RowSelectionFlagTests: XCTestCase {
    private let a = MailTarget.thread(account: "primary", id: "a")
    private let b = MailTarget.thread(account: "primary", id: "b")
    private let c = MailTarget.thread(account: "primary", id: "c")

    private func coordinator() throws -> MailboxCoordinator {
        MailboxCoordinator(store: try MailStore())
    }

    func testAFlagFollowsItsRowsSelection() throws {
        let m = try coordinator()
        let flagA = m.selectionFlag(for: a)
        XCTAssertFalse(flagA.isSelected)
        m.selectFromList(a)
        XCTAssertTrue(flagA.isSelected)
        m.selectFromList(b)
        XCTAssertFalse(flagA.isSelected)
        XCTAssertTrue(m.selectionFlag(for: b).isSelected)
        m.selectFromList([a, b])
        XCTAssertTrue(flagA.isSelected)
        XCTAssertTrue(m.selectionFlag(for: b).isSelected)
    }

    func testAFlagMadeAfterTheSelectionStartsSelected() throws {
        let m = try coordinator()
        m.selectFromList(c)
        XCTAssertTrue(m.selectionFlag(for: c).isSelected)
        XCTAssertTrue(m.selectionFlag(for: c) === m.selectionFlag(for: c), "one flag per row")
    }

    /// The point of the flags: moving the selection between two OTHER rows tells this row nothing.
    func testMovingTheSelectionBetweenOtherRowsDoesNotNotifyARow() throws {
        let m = try coordinator()
        m.selectFromList(b)
        final class Box: @unchecked Sendable { var notified = false }
        let box = Box()
        withObservationTracking {
            _ = m.selectionFlag(for: a).isSelected
        } onChange: { box.notified = true }
        m.selectFromList(c)
        XCTAssertFalse(box.notified, "row a was told about a move from b to c")
        m.selectFromList(a)
        XCTAssertTrue(box.notified, "row a was not told it became selected")
    }
}
