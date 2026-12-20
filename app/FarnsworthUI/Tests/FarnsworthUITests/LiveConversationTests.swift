import XCTest
@testable import FarnsworthUI
import MailStore

/// GRE-449: a reply that lands while you are reading appears in the open conversation.
///
/// `syncNow` deliberately never reloaded the pane, because a full `load` re-seeds which messages are
/// open and resets every web view's scroll (GRE-281), and `reloadThreadState` only refreshes stars and
/// chips. So the list row updated and the conversation did not.
@MainActor
final class LiveConversationTests: XCTestCase {
    private func store() async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertLabels([Label(id: "UNREAD", name: "Unread", type: "system"),
                                  Label(id: "INBOX", name: "Inbox", type: "system")])
        try await s.upsertThreads([Thread(id: "T"), Thread(id: "T2")])
        try await s.upsertMessages([
            Message(id: "m1", threadId: "T", sender: "a@x.com", subject: "S",
                    internalDate: Date(timeIntervalSince1970: 1)),
            Message(id: "m2", threadId: "T", sender: "b@x.com", subject: "S",
                    internalDate: Date(timeIntervalSince1970: 2)),
            Message(id: "n1", threadId: "T2", sender: "c@x.com", subject: "S2",
                    internalDate: Date(timeIntervalSince1970: 3)),
        ])
        return s
    }

    private func arrive(_ s: MailStore, id: String, at date: TimeInterval, unread: Bool = true) async throws {
        try await s.upsertMessages([Message(id: id, threadId: "T", sender: "new@x.com", subject: "S",
                                            internalDate: Date(timeIntervalSince1970: date))])
        if unread { try await s.upsertMessageLabels([MessageLabel(messageId: id, labelId: "UNREAD")]) }
    }

    func testAReplyArrivingAppearsInTheOpenConversation() async throws {
        let s = try await store()
        let model = ReadingPaneModel(store: s)
        await model.load(.thread("T"), accounts: [Account.migratedID])
        XCTAssertEqual(model.messages.map(\.id), ["m1", "m2"])

        try await arrive(s, id: "m3", at: 3)
        await model.refreshMessages()

        XCTAssertEqual(model.messages.map(\.id), ["m1", "m2", "m3"])
    }

    /// The whole reason this is a merge and not a reload: what the reader has open must stay open.
    func testWhatIsOpenStaysOpenWhenAReplyArrives() async throws {
        let s = try await store()
        let model = ReadingPaneModel(store: s)
        await model.load(.thread("T"), accounts: [Account.migratedID])
        model.setAllExpanded(true)
        XCTAssertEqual(model.expanded, ["m1", "m2"])

        try await arrive(s, id: "m3", at: 3)
        await model.refreshMessages()

        XCTAssertTrue(model.expanded.contains("m1"))
        XCTAssertTrue(model.expanded.contains("m2"), "a reload would have closed these")
    }

    /// A judgement call, named so changing it is deliberate. `defaultExpanded` opens unread mail, but
    /// following that here would expand a message under someone mid-read and move everything below it.
    func testANewlyArrivedMessageArrivesCollapsed() async throws {
        let s = try await store()
        let model = ReadingPaneModel(store: s)
        await model.load(.thread("T"), accounts: [Account.migratedID])

        try await arrive(s, id: "m3", at: 3, unread: true)
        await model.refreshMessages()

        XCTAssertFalse(model.expanded.contains("m3"), "nothing above it moves")
    }

    /// A message deleted in Gmail has to leave, and must not strand its expansion state.
    func testAMessageThatVanishesLeavesTheConversation() async throws {
        let s = try await store()
        let model = ReadingPaneModel(store: s)
        await model.load(.thread("T"), accounts: [Account.migratedID])
        model.setAllExpanded(true)

        try await s.deleteMessages(ids: ["m2"])
        await model.refreshMessages()

        XCTAssertEqual(model.messages.map(\.id), ["m1"])
        XCTAssertFalse(model.expanded.contains("m2"))
    }

    /// The guard that matters. This runs from `syncNow`, so it can be in flight when the user opens a
    /// different conversation; applying one thread's messages to another is the §8.6 failure the
    /// generation and target checks exist to prevent.
    func testARefreshCannotApplyOneThreadsMessagesToAnother() async throws {
        let s = try await store()
        let model = ReadingPaneModel(store: s)
        await model.load(.thread("T"), accounts: [Account.migratedID])
        let gate = CommitGate()
        model.beforeCommit = { @MainActor point in if point == .threadState { await gate.holdIfArmed() } }

        let held = Task { await model.refreshMessages() }
        await waitUntilHeld(gate)
        await model.load(.thread("T2"), accounts: [Account.migratedID])     // the user opens something else mid-refresh
        gate.release()
        await held.value

        XCTAssertEqual(model.target, .thread("T2"))
        XCTAssertEqual(model.messages.map(\.id), ["n1"], "T's messages never reached T2's pane")
    }

    /// An unchanged conversation must not churn: replacing the array with an equal one re-identifies
    /// every row for SwiftUI and would reset the web views this whole design exists to protect.
    ///
    /// Asserted on the COMMIT COUNT, not on the ids. The first version of this test compared ids and
    /// expansion, and measured vacuous: both are identical whether or not the array was replaced, so it
    /// passed with the guard removed. The count is the only thing that can see the difference.
    func testARefreshWithNothingNewCommitsNothing() async throws {
        let s = try await store()
        let model = ReadingPaneModel(store: s)
        await model.load(.thread("T"), accounts: [Account.migratedID])
        model.setAllExpanded(true)
        XCTAssertEqual(model.messageRefreshCommits, 0)

        await model.refreshMessages()

        XCTAssertEqual(model.messageRefreshCommits, 0, "nothing arrived, so nothing is touched")
        XCTAssertEqual(model.messages.map(\.id), ["m1", "m2"])
        XCTAssertEqual(model.expanded, ["m1", "m2"])
    }

    /// The other side of it: a refresh that DOES change the conversation commits exactly once.
    func testARefreshThatChangesTheConversationCommitsOnce() async throws {
        let s = try await store()
        let model = ReadingPaneModel(store: s)
        await model.load(.thread("T"), accounts: [Account.migratedID])

        try await arrive(s, id: "m3", at: 3)
        await model.refreshMessages()
        await model.refreshMessages()   // the second has nothing left to do

        XCTAssertEqual(model.messageRefreshCommits, 1)
    }
}
