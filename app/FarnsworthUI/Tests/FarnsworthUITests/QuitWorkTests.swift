import XCTest
import AppKit
@testable import FarnsworthUI
import MailStore

/// What ⌘Q waits for and for how long (review 2026-12-18: compose #1 and #2, sync #1). Nothing a person
/// wrote may be dropped without a word, and nothing stuck may hold the quit past its deadline.
@MainActor
final class QuitWorkTests: XCTestCase {
    private typealias FakeComposing = ComposeModelTests.FakeComposing
    private typealias FakeOutboxing = ComposeModelTests.FakeOutboxing
    private typealias Gate = ComposeModelTests.SendGate

    private func quit(_ windows: OpenComposeWindows, sendOutbox: (@MainActor @Sendable () async -> Void)? = nil,
                      sendChanges: (@MainActor @Sendable () async -> Void)? = nil,
                      deadline: Duration = .seconds(5)) async -> (risk: QuitRisk, took: Duration) {
        let start = ContinuousClock.now
        let risk = await QuitWork.run(composing: windows, pending: PendingCloseWork(), sendOutbox: sendOutbox,
                                      sendChanges: sendChanges, deadline: deadline)
        return (risk, ContinuousClock.now - start)
    }

    private func typed(_ c: FakeComposing, _ ob: FakeOutboxing = FakeOutboxing()) async throws -> ComposeModel {
        let m = await ComposeModel(intent: .new(to: ""), store: try MailStore(), composing: c, outbox: ob)
        m.to = "a@b.com"; m.subject = "S"; m.body = NSAttributedString(string: "typed")
        return m
    }

    /// Releases a gate after a while, so a regression ends the test late instead of hanging the suite.
    private func release(_ gate: Gate, after delay: Duration) -> Task<Void, Never> {
        Task { try? await Task.sleep(for: delay); await gate.release() }
    }

    // MARK: a send still running

    func testASendStillRunningIsWaitedForAndThenSent() async throws {
        let gate = Gate(), ob = FakeOutboxing()
        ob.gate = gate
        let m = try await typed(FakeComposing(), ob)
        let windows = OpenComposeWindows()
        windows.opened(m)
        let send = Task { await m.send() }
        let entered = await ComposeModelTests.gateEntered(gate)
        XCTAssertTrue(entered)
        XCTAssertTrue(windows.needsSaving, "quitting would not even wait for a window that says Sending…")

        let opener = release(gate, after: .milliseconds(100))
        var queuedAtFlush: [Bool] = []
        let (risk, _) = await quit(windows, sendOutbox: { queuedAtFlush.append(ob.enqueued != nil) })
        XCTAssertEqual(ob.enqueued?.to, "a@b.com", "the message never reached the outbox")
        XCTAssertEqual(queuedAtFlush.last, true, "the outbox was not sent after the message joined it")
        XCTAssertEqual(risk, QuitRisk())
        await send.value; await opener.value
    }

    func testASendThatCannotFinishIsReportedAtTheDeadline() async throws {
        let gate = Gate(), ob = FakeOutboxing()
        ob.gate = gate
        let m = try await typed(FakeComposing(), ob)
        let windows = OpenComposeWindows()
        windows.opened(m)
        let send = Task { await m.send() }
        _ = await ComposeModelTests.gateEntered(gate)

        let opener = release(gate, after: .seconds(3))
        let (risk, took) = await quit(windows, deadline: .milliseconds(200))
        XCTAssertLessThan(took, .seconds(2))
        XCTAssertEqual(risk, QuitRisk(unsent: 1, unsentTextAtRisk: true))
        await opener.value; await send.value
        // Kept open (Cancel): the send went on by itself, once.
        XCTAssertEqual(m.sendState, .queued)
    }

    /// Gmail refuses while quitting waits: the text is saved, and the person still hears it was not sent.
    func testASendThatFailsWhileQuittingIsSavedAndReported() async throws {
        let gate = Gate(), ob = FakeOutboxing(), c = FakeComposing()
        ob.gate = gate; ob.shouldThrow = true
        let m = try await typed(c, ob)
        let windows = OpenComposeWindows()
        windows.opened(m)
        let send = Task { await m.send() }
        _ = await ComposeModelTests.gateEntered(gate)

        let opener = release(gate, after: .milliseconds(50))
        let (risk, _) = await quit(windows)
        XCTAssertEqual(c.saveDraftCallCount, 1, "the text was not saved to Drafts")
        XCTAssertEqual(risk, QuitRisk(unsent: 1, unsentTextAtRisk: false))
        await send.value; await opener.value
    }

    /// Send pressed while an autosave is writing waits for it before it says "Sending…": still a send.
    func testASendWaitingOnAnAutosaveIsWaitedFor() async throws {
        let gate = Gate(), c = FakeComposing(), ob = FakeOutboxing()
        c.saveGate = gate
        let m = try await typed(c, ob)
        let windows = OpenComposeWindows()
        windows.opened(m)
        let autosave = Task { await m.saveDraftNow() }
        _ = await ComposeModelTests.gateEntered(gate)
        let send = Task { await m.send() }
        while m.pendingSaveWaiters == 0 { try await Task.sleep(for: .milliseconds(1)) }

        let opener = release(gate, after: .milliseconds(50))
        var queuedAtFlush: [Bool] = []
        let (risk, _) = await quit(windows, sendOutbox: { queuedAtFlush.append(ob.enqueuedExisting != nil) })
        XCTAssertEqual(queuedAtFlush.last, true)
        XCTAssertEqual(risk, QuitRisk())
        _ = await autosave.value; await send.value; await opener.value
    }

    /// Escape closes a window that says "Sending…" at once; its send goes on, so quitting still waits.
    func testAWindowClosedWhileSendingIsStillWaitedFor() async throws {
        let gate = Gate(), ob = FakeOutboxing()
        ob.gate = gate
        let m = try await typed(FakeComposing(), ob)
        let windows = OpenComposeWindows()
        windows.opened(m)
        let send = Task { await m.send() }
        _ = await ComposeModelTests.gateEntered(gate)
        windows.closed(m)
        XCTAssertTrue(windows.needsSaving)
        await gate.release(); await send.value
        XCTAssertFalse(windows.needsSaving, "queued: nothing left to wait for")
    }

    // MARK: the deadline

    func testAStuckSaveDoesNotHoldTheQuitPastItsDeadline() async throws {
        let gate = Gate(), c = FakeComposing()
        c.saveGate = gate
        let m = try await typed(c)
        let windows = OpenComposeWindows()
        windows.opened(m)
        let opener = release(gate, after: .seconds(3))
        let (risk, took) = await quit(windows, deadline: .milliseconds(200))
        XCTAssertLessThan(took, .seconds(2), "quitting waited for the stuck save's own end")
        XCTAssertEqual(risk, QuitRisk(unsaved: 1))
        await opener.value
    }

    /// `LiveFlush` runs its work in an unstructured task behind whatever flush is already running.
    func testAStuckFlushDoesNotHoldTheQuitPastItsDeadline() async throws {
        let gate = Gate()
        let opener = release(gate, after: .seconds(3))
        let (risk, took) = await quit(OpenComposeWindows(), sendChanges: {
            await Task { await gate.enter() }.value
        }, deadline: .milliseconds(200))
        XCTAssertLessThan(took, .seconds(2), "quitting waited for the stuck flush's own end")
        XCTAssertEqual(risk, QuitRisk(), "the queue is on disk: nothing to ask about")
        await opener.value
    }

    // MARK: the alert's accuracy

    /// An edited window whose last save landed holds nothing to lose, however the rest of the wait ends.
    func testAWindowAlreadySavedIsNotReportedWhenTheDeadlinePasses() async throws {
        let m = try await typed(FakeComposing())
        let windows = OpenComposeWindows()
        windows.opened(m)
        let saved = await m.saveDraftNow()
        XCTAssertTrue(saved)
        let gate = Gate()
        let opener = release(gate, after: .seconds(1))
        let (risk, _) = await quit(windows, sendChanges: { await gate.enter() }, deadline: .milliseconds(100))
        XCTAssertEqual(risk, QuitRisk(), "Gmail holds exactly what is on screen")
        XCTAssertFalse(windows.needsSaving)
        await opener.value
    }

    func testTheAlertSaysWhatIsAtStake() {
        XCTAssertEqual(QuitRisk(unsaved: 1).title, "Some messages couldn't be saved to Drafts.")
        XCTAssertEqual(QuitRisk(unsent: 1, unsentTextAtRisk: true).title, "A message hasn't been sent yet.")
        XCTAssertTrue(QuitRisk(unsent: 1, unsentTextAtRisk: true).message.contains("may be lost"))
        XCTAssertFalse(QuitRisk(unsent: 1).message.contains("lost"), "its text is in Drafts")
        XCTAssertTrue(QuitRisk(unsent: 1, unsaved: 1).title.contains("sent or saved"))
    }
}
