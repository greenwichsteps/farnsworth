import XCTest
@testable import FarnsworthUI
import MailStore

/// Holds one `ReadingPaneModel` operation at its commit point until released (GRE-435).
///
/// The "hold only once" state lives here rather than in a captured `var`, which Swift 6 strict
/// concurrency does not allow a closure to mutate.
@MainActor
final class CommitGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var remainingHolds = 1
    private(set) var isHeld = false

    func holdIfArmed() async {
        guard remainingHolds > 0 else { return }
        remainingHolds -= 1
        isHeld = true
        await withCheckedContinuation { continuation = $0 }
    }

    /// Also disarms. After a timed-out `waitUntilHeld` the operation may reach `holdIfArmed()` late,
    /// and it must then run straight through rather than hang the `await` on its task.
    func release() {
        remainingHolds = 0
        continuation?.resume()
        continuation = nil
        isHeld = false
    }
}

/// Waits against a deadline, so a broken test fails instead of hanging the suite.
@MainActor
func waitUntilHeld(_ gate: CommitGate, file: StaticString = #filePath, line: UInt = #line) async {
    let deadline = Date().addingTimeInterval(5)
    while !gate.isHeld {
        if Date() > deadline {
            XCTFail("the held operation never reached the gate", file: file, line: line)
            return
        }
        try? await Task.sleep(for: .milliseconds(1))
    }
}

/// GRE-435, spec §8.6. Each test is proven by the mutation that removes the protection it names.
@MainActor
final class ReadingPaneRaceTests: XCTestCase {
    private func store(threads: [String] = ["A"]) async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertLabels([Label(id: "INBOX", name: "INBOX", type: "system"),
                                  Label(id: "STARRED", name: "STARRED", type: "system")])
        for t in threads {
            try await s.upsertThreads([Thread(id: t)])
            try await s.upsertMessages([Message(id: "\(t)1", threadId: t, sender: "a@x.com", subject: t,
                                                internalDate: Date(timeIntervalSince1970: 1))])
            try await s.upsertMessageLabels([MessageLabel(messageId: "\(t)1", labelId: "INBOX")])
        }
        return s
    }

    /// Rule 2: fails with the trailing `reloadThreadState()` in `load` removed.
    func testAStarWrittenWhileALoadIsHeldIsShownOnceTheLoadCommits() async throws {
        let s = try await store()
        let model = ReadingPaneModel(store: s)
        let gate = CommitGate()
        model.beforeCommit = { point in if point == .load { await gate.holdIfArmed() } }

        let loading = Task { await model.load(.thread("A"), accounts: [Account.migratedID]) }
        await waitUntilHeld(gate)
        // The GRE-435 interleave: the write lands after `load` read the stars and before it commits.
        try await s.toggleLabel(messageID: "A1", labelID: "STARRED")
        gate.release()
        await loading.value

        XCTAssertEqual(model.messages.first?.isStarred, true,
                       "a hollow star over a starred message is the GRE-427 C1 state")
    }

    /// Rule 1: fails with the `loadGeneration` check removed.
    func testANewerLoadWinsOverAnOlderOneThatCommitsLater() async throws {
        let s = try await store(threads: ["A", "B"])
        let model = ReadingPaneModel(store: s)
        let gate = CommitGate()
        model.beforeCommit = { point in if point == .load { await gate.holdIfArmed() } }

        let loadingA = Task { await model.load(.thread("A"), accounts: [Account.migratedID]) }
        await waitUntilHeld(gate)
        await model.load(.thread("B"), accounts: [Account.migratedID])
        gate.release()
        await loadingA.value

        XCTAssertEqual(model.target, .thread("B"))
        XCTAssertEqual(model.messages.map(\.id), ["B1"])
    }

    /// Rule 3: fails with the `stateGeneration` check removed.
    func testAnOlderRefreshThatFinishesLastDoesNotOverwriteANewerOne() async throws {
        let s = try await store()
        let model = ReadingPaneModel(store: s)
        await model.load(.thread("A"), accounts: [Account.migratedID])
        let gate = CommitGate()
        model.beforeCommit = { point in if point == .threadState { await gate.holdIfArmed() } }

        let older = Task { await model.reloadThreadState() }   // reads "unstarred", then is held
        await waitUntilHeld(gate)
        try await s.toggleLabel(messageID: "A1", labelID: "STARRED")
        await model.reloadThreadState()                         // reads "starred" and applies
        XCTAssertEqual(model.messages.first?.isStarred, true)
        gate.release()
        await older.value

        XCTAssertEqual(model.messages.first?.isStarred, true, "the older, stale refresh must not win")
    }

    /// Rule 4: fails with the increment in `clear()` removed.
    func testClearingWhileALoadIsHeldLeavesThePaneEmpty() async throws {
        let s = try await store()
        let model = ReadingPaneModel(store: s)
        let gate = CommitGate()
        model.beforeCommit = { point in if point == .load { await gate.holdIfArmed() } }

        let loading = Task { await model.load(.thread("A"), accounts: [Account.migratedID]) }
        await waitUntilHeld(gate)
        model.clear()
        gate.release()
        await loading.value

        XCTAssertTrue(model.messages.isEmpty)
        XCTAssertNil(model.target)
    }

    /// Rule 5: fails with `self.target = target` moved above the generation check. A refresh reads
    /// `target`, so set early it reads B's state while the pane still holds A's messages.
    func testARefreshDuringAHeldLoadKeepsTheDisplayedConversationsStarsAndChips() async throws {
        let s = try await store(threads: ["A", "B"])
        try await s.upsertLabels([Label(id: "L1", name: "Mercury", type: "user")])   // before the FK row
        try await s.upsertMessageLabels([MessageLabel(messageId: "A1", labelId: "L1")])
        try await s.toggleLabel(messageID: "A1", labelID: "STARRED")
        let model = ReadingPaneModel(store: s)
        await model.load(.thread("A"), accounts: [Account.migratedID])
        let gate = CommitGate()
        model.beforeCommit = { point in if point == .load { await gate.holdIfArmed() } }

        let loadingB = Task { await model.load(.thread("B"), accounts: [Account.migratedID]) }
        await waitUntilHeld(gate)
        await model.reloadThreadState()   // a sync or a star elsewhere, while A is still on screen

        XCTAssertEqual(model.messages.first?.isStarred, true,
                       "a hollow star over a starred message is the GRE-427 C1 state")
        XCTAssertEqual(model.labelChips.map(\.id), ["INBOX", "L1"], "A's chips, not B's")
        gate.release()
        await loadingB.value

        XCTAssertEqual(model.target, .thread("B"))
        XCTAssertEqual(model.messages.map(\.id), ["B1"])
    }

    /// Chips commit with the messages rather than a render later (ruling R10). Fails with
    /// `labelChips = []` restored in `load`: the chips would then wait for the trailing refresh.
    func testChipsArriveInTheSameCommitAsTheMessages() async throws {
        let s = try await store()
        try await s.upsertLabels([Label(id: "L1", name: "Mercury", type: "user")])
        try await s.upsertMessageLabels([MessageLabel(messageId: "A1", labelId: "L1")])
        let model = ReadingPaneModel(store: s)
        let gate = CommitGate()
        model.beforeCommit = { point in if point == .threadState { await gate.holdIfArmed() } }

        let loading = Task { await model.load(.thread("A"), accounts: [Account.migratedID]) }
        await waitUntilHeld(gate)   // the load has committed; its trailing refresh is held

        XCTAssertEqual(model.messages.map(\.id), ["A1"])
        XCTAssertEqual(model.labelChips.map(\.id), ["INBOX", "L1"])
        gate.release()
        await loading.value
    }

    /// Rule 5 for a single message (GRE-448): fails with `self.target = target` moved above the
    /// generation check, because the refresh would then read B1's labels and apply them to A1 on screen.
    func testARefreshDuringAHeldMessageLoadKeepsTheDisplayedMessagesStar() async throws {
        let s = try await store(threads: ["A", "B"])
        try await s.toggleLabel(messageID: "A1", labelID: "STARRED")
        let model = ReadingPaneModel(store: s)
        await model.load(.message("A1"), accounts: [Account.migratedID])
        let gate = CommitGate()
        model.beforeCommit = { point in if point == .load { await gate.holdIfArmed() } }

        let loadingB = Task { await model.load(.message("B1"), accounts: [Account.migratedID]) }
        await waitUntilHeld(gate)
        await model.reloadThreadState()   // a sync or a star elsewhere, while A1 is still on screen

        XCTAssertEqual(model.messages.map(\.id), ["A1"])
        XCTAssertEqual(model.messages.first?.isStarred, true, "A1's star, not B1's")
        gate.release()
        await loadingB.value

        XCTAssertEqual(model.target, .message("B1"))
        XCTAssertEqual(model.messages.map(\.id), ["B1"])
    }
}
