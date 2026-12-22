import XCTest
@testable import FarnsworthUI
import MailStore

/// The reading pane's "This message is Spam." bar and its Not Spam button (GRE-523). Before it, Not
/// Spam was reachable from the menu bar alone: the toolbar has no spam control, and GRE-392 hides Move
/// to, which holds the spam pair, in Spam.
@MainActor
final class SpamBarTests: XCTestCase {
    /// Queued mutations stay queued, so the tests read exactly what the button wrote.
    actor FakeFlush: MutationFlushing { func flush() async -> FlushOutcome { FlushOutcome() } }

    private func message(inSpam: Bool) -> ReadingMessage {
        ReadingMessage(id: "m1", accountId: Account.migratedID, sender: "A", senderAddress: "a@b.com",
                       senderAddressDisplay: "a@b.com", date: "", dateCompact: "", snippet: "",
                       isUnread: false, isStarred: false, isSent: false, isDraft: false, isInTrash: false,
                       to: [], cc: [], bcc: [], body: .plain(visible: "hi", quoted: nil), attachments: [],
                       isInSpam: inSpam, hasRemoteImages: false, imagePolicy: .embeddedOnly)
    }

    func testTheBarShowsForSpamAndOnlyForSpam() {
        XCTAssertTrue(SpamBar.isShown(for: message(inSpam: true)))
        XCTAssertFalse(SpamBar.isShown(for: message(inSpam: false)))
    }

    /// Two spam threads, t2 newer. The PANE holds t1 while the selection has moved on to t2, which is
    /// the window a body fetch opens (GRE-447). The button is drawn over t1, so t1 is what it rescues:
    /// an implementation reading the selection rescues t2 instead and fails both assertions.
    private func spamCoordinator() async throws -> (MailboxCoordinator, MailStore) {
        let s = try MailStore()
        try await s.upsertLabels([Label(id: "INBOX", name: "INBOX", type: "system"),
                                  Label(id: "SPAM", name: "SPAM", type: "system")])
        for i in 1...2 {
            try await s.upsertThreads([Thread(id: "t\(i)")])
            try await s.upsertMessages([Message(id: "m\(i)", threadId: "t\(i)", sender: "a@b.com", subject: "S",
                                                internalDate: Date(timeIntervalSince1970: TimeInterval(i)))])
            try await s.upsertMessageLabels([MessageLabel(messageId: "m\(i)", labelId: "SPAM")])
        }
        let c = MailboxCoordinator(store: s, flush: FakeFlush())
        await c.start()
        await c.select(item: .systemLabel(id: "SPAM", name: "Spam"))
        return (c, s)
    }

    func testNotSpamRescuesTheConversationOnScreenNotTheSelection() async throws {
        let (c, s) = try await spamCoordinator()
        await c.select(.thread("t1"))
        c.selectFromList(.thread("t2"))   // the selection moves; the pane has not reloaded yet

        await c.notSpamOpenConversation()

        let pend = try await s.pendingMutations()
        XCTAssertTrue(pend.contains { $0.messageId == "m1" && $0.addLabelIDs.contains("INBOX")
                                        && $0.removeLabelIDs.contains("SPAM") },
                      "Not Spam must rescue the conversation it is drawn over")
        XCTAssertFalse(pend.contains { $0.messageId == "m2" }, "and nothing else")
    }

    /// The whole point of the button: the conversation leaves Spam, so its row goes and the pane stops
    /// showing it. What opens instead is Settings > Viewing > After archive or delete, run in a task
    /// (`openSuccessorTask`) that the test awaits: asserting before it finished passed only on a fast
    /// Mac, and failed on GitHub's macOS 26 runner (public CI, build 6).
    func testNotSpamTakesTheConversationOutOfSpamAndOpensTheNextRow() async throws {
        let (c, _) = try await spamCoordinator()
        c.nextSelection = .below          // the default; t1 was the last row, so the one above opens
        await c.select(.thread("t1"))

        await c.notSpamOpenConversation()
        await c.openSuccessorTask?.value

        XCTAssertEqual(c.list.rows.map(\.id), [.thread("t2")])
        XCTAssertEqual(c.reading.target, .thread("t2"), "the pane must not keep showing mail that has left the mailbox")
    }

    func testNotSpamWithOpenNothingEmptiesThePane() async throws {
        let (c, _) = try await spamCoordinator()
        c.nextSelection = .none
        await c.select(.thread("t1"))

        await c.notSpamOpenConversation()
        await c.openSuccessorTask?.value

        XCTAssertEqual(c.list.rows.map(\.id), [.thread("t2")])
        XCTAssertNil(c.reading.target, "the pane must not keep showing mail that has left the mailbox")
    }

    func testWithNothingOnScreenItDoesNothing() async throws {
        let (c, s) = try await spamCoordinator()
        await c.notSpamOpenConversation()
        let pend = try await s.pendingMutations()
        XCTAssertTrue(pend.isEmpty)
    }
}
