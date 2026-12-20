import XCTest
@testable import FarnsworthUI
import MailStore

/// Archive, trash or move the message you are reading and the next one opens, as in Apple Mail and
/// another Mac mail app's default "row below" (founder, 2026-09-29). It used to empty the pane and select
/// nothing, so triage took a keystroke AND a click per message.
@MainActor
final class NextAfterArchiveTests: XCTestCase {
    /// Three Inbox conversations; the list shows them newest first: t3, t2, t1.
    private func inbox() async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertLabels(["INBOX", "TRASH"].map { Label(id: $0, name: $0, type: "system") })
        for i in 1...3 {
            try await s.upsertThreads([Thread(id: "t\(i)")])
            try await s.upsertMessages([Message(id: "m\(i)", threadId: "t\(i)", sender: "s\(i)@x.com",
                                                subject: "S\(i)", snippet: "", internalDate: Date(timeIntervalSince1970: Double(i)))])
            try await s.upsertMessageLabels([MessageLabel(messageId: "m\(i)", labelId: "INBOX")])
            try await s.setBody(MessageBody(messageId: "m\(i)", html: nil, plain: "body \(i)"), messageID: "m\(i)")
        }
        return s
    }

    private func coordinator() async throws -> MailboxCoordinator {
        let c = MailboxCoordinator(store: try await inbox())
        await c.start()
        XCTAssertEqual(c.list.rows.map(\.id), [MailTarget.thread("t3"), .thread("t2"), .thread("t1")])
        return c
    }

    // MARK: the rule itself

    func testTheSuccessorIsTheRowBelowElseTheRowAbove() {
        let rows: [MailTarget] = [.thread("a"), .thread("b"), .thread("c"), .thread("d")]
        XCTAssertEqual(MailboxCoordinator.successor(removing: [.thread("b")], in: rows), .thread("c"))
        XCTAssertEqual(MailboxCoordinator.successor(removing: [.thread("d")], in: rows), .thread("c"), "the last row: go up")
        XCTAssertEqual(MailboxCoordinator.successor(removing: [.thread("b"), .thread("c")], in: rows), .thread("d"),
                       "a block: the row after the whole block")
        XCTAssertEqual(MailboxCoordinator.successor(removing: [.thread("c"), .thread("d")], in: rows), .thread("b"))
        XCTAssertNil(MailboxCoordinator.successor(removing: Set(rows), in: rows), "nothing left")
        XCTAssertNil(MailboxCoordinator.successor(removing: [.thread("zz")], in: rows), "not listed at all")
    }

    // MARK: through the coordinator

    func testArchivingTheOpenMessageOpensTheOneBelow() async throws {
        let c = try await coordinator()
        await c.select(.thread("t2"))
        await c.archive(.thread("t2"))
        await c.openSuccessorTask?.value
        XCTAssertEqual(c.selectedTargets, [.thread("t1")])
        XCTAssertEqual(c.reading.target, .thread("t1"), "the next message is open, not just selected")
    }

    func testArchivingTheLastRowOpensTheOneAbove() async throws {
        let c = try await coordinator()
        await c.select(.thread("t1"))
        await c.archive(.thread("t1"))
        await c.openSuccessorTask?.value
        XCTAssertEqual(c.selectedTargets, [.thread("t2")])
    }

    func testTrashingOpensTheNextToo() async throws {
        let c = try await coordinator()
        await c.select(.thread("t3"))
        await c.trash(.thread("t3"))
        await c.openSuccessorTask?.value
        XCTAssertEqual(c.selectedTargets, [.thread("t2")])
    }

    func testArchivingTheOnlyMessageLeavesNothingSelected() async throws {
        let c = try await coordinator()
        await c.select(.thread("t3"))
        await c.archive(.thread("t3"))
        await c.select(.thread("t2"))
        await c.archive(.thread("t2"))
        await c.select(.thread("t1"))
        await c.archive(.thread("t1"))
        await c.openSuccessorTask?.value
        XCTAssertTrue(c.selectedTargets.isEmpty)
        XCTAssertNil(c.reading.target)
    }

    /// A right-click archive of a row you are NOT reading must leave your reading alone.
    func testArchivingAnotherRowLeavesTheOpenMessageAlone() async throws {
        let c = try await coordinator()
        await c.select(.thread("t3"))
        await c.archive(.thread("t1"))
        await c.openSuccessorTask?.value
        XCTAssertEqual(c.selectedTargets, [.thread("t3")])
        XCTAssertEqual(c.reading.target, .thread("t3"))
    }

    func testABulkArchiveOpensTheRowAfterTheBlock() async throws {
        let c = try await coordinator()
        c.selectFromList([.thread("t3"), .thread("t2")])
        await c.archive([.thread("t3"), .thread("t2")])
        await c.openSuccessorTask?.value
        XCTAssertEqual(c.selectedTargets, [.thread("t1")])
    }
}
