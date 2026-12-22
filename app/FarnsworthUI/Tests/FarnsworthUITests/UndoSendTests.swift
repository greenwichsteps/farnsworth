import XCTest
@testable import FarnsworthUI
import MailStore

/// Undo Send (GRE-200), the app half: the compose window asks for the hold, and the coordinator
/// offers the take-back for exactly as long as the hold lasts.
///
/// Whether a held message actually stays put is the foundation's job and is tested there
/// (`UndoSendTests` in GmailSyncTests). Nothing here reimplements that.
@MainActor
final class UndoSendAppTests: XCTestCase {
    private typealias FakeComposing = ComposeModelTests.FakeComposing
    private typealias FakeOutboxing = ComposeModelTests.FakeOutboxing
    private typealias SendGate = ComposeModelTests.SendGate

    private func store() async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertLabels([Label(id: "INBOX", name: "INBOX", type: "system")])
        try await s.upsertThreads([Thread(id: "T")])
        try await s.upsertMessages([Message(id: "m1", threadId: "T", sender: "a@x.com", toRecipients: "b@y.com",
                                            subject: "S", internalDate: Date(timeIntervalSince1970: 1))])
        try await s.upsertMessageLabels([MessageLabel(messageId: "m1", labelId: "INBOX")])
        try await s.setBody(MessageBody(messageId: "m1", html: nil, plain: "body"), messageID: "m1")
        return s
    }

    private func compose(_ ob: FakeOutboxing, delay: Double) async throws -> ComposeModel {
        let m = await ComposeModel(intent: .new(to: "b@y.com"), store: try await store(),
                                   composing: FakeComposing(),
                                   outbox: ob, undoSendDelay: delay)
        m.subject = "Hi"
        return m
    }

    // MARK: the compose half

    func testTheDelayReachesTheOutboxAsAHold() async throws {
        let ob = FakeOutboxing()
        let m = try await compose(ob, delay: 10)
        let before = Date()
        await m.send()
        let hold = try XCTUnwrap(ob.lastSendAfter, "enqueue was never called")
        let when = try XCTUnwrap(hold, "the send was queued with no hold at all")
        XCTAssertGreaterThanOrEqual(when.timeIntervalSince(before), 10)
        XCTAssertEqual(m.queuedHoldSeconds, 10)
        XCTAssertEqual(m.queuedEntryID, "entry-1")
    }

    /// Off means off. A delay nobody asked for is a delay nobody can explain, and it would slow down
    /// every send in the app.
    func testNoDelayMeansNoHold() async throws {
        let ob = FakeOutboxing()
        let m = try await compose(ob, delay: 0)
        await m.send()
        let hold = try XCTUnwrap(ob.lastSendAfter)
        XCTAssertNil(hold)
        XCTAssertEqual(m.queuedHoldSeconds, 0)
    }

    /// The same ordering rule as Send and Archive: `send()` awaits again after publishing `.queued`,
    /// so anything the host reads at that moment must already be set.
    ///
    /// The hold is therefore recorded at the TOP of `send()`, before the enqueue that could suspend,
    /// and this asserts it from inside the gate — while `.sending`, with the enqueue parked. Asserting
    /// after `send()` returns proves nothing: an earlier version of this test did exactly that and
    /// passed with the assignment moved after `sendState = .queued`, with the whole suite green.
    /// `queuedEntryID` needs no such hoist, because the statement that assigns it is the one that
    /// precedes `.queued`, so there is no window in which it could be read unset.
    func testTheHoldIsRecordedBeforeAnythingCanPublishTheSend() async throws {
        let ob = FakeOutboxing()
        let gate = SendGate()
        let m = try await compose(ob, delay: 5)
        ob.gate = gate

        let sending = Task { await m.send() }
        // Bounded (GRE-512 final review, M5): an unbounded poll hangs the runner if the gate is never
        // reached, instead of failing.
        guard await ComposeModelTests.gateEntered(gate) else {
            await gate.release(); await sending.value
            return XCTFail("the send never reached the outbox")
        }
        XCTAssertEqual(m.sendState, .sending)
        XCTAssertEqual(m.queuedHoldSeconds, 5,
                       "the hold was not recorded until after the enqueue, so a host reading it at "
                           + ".queued can see zero and offer no undo")
        await gate.release()
        await sending.value
        XCTAssertEqual(m.sendState, .queued)
        XCTAssertEqual(m.queuedEntryID, "entry-1")
    }

    /// The undo offer and the status line have different lifetimes. Sharing one clear task meant that
    /// archiving anything inside the window replaced "Message sent. [Undo]" with "Archived" and took
    /// the Undo with it, while the message was still held and still perfectly undoable.
    func testATriageActionDuringTheWindowDoesNotWithdrawTheUndoOffer() async throws {
        let ob = FakeOutboxing()
        let c = try await coordinator(ob)
        await c.afterSend(.init(archiveThreadID: nil, archiveAccountID: nil, entryID: "e1", holdSeconds: 5))
        XCTAssertEqual(c.statusAction?.title, "Undo Send")

        await c.select(item: .systemLabel(id: "INBOX", name: "Inbox"))
        await c.archive(.thread("T"))

        XCTAssertEqual(c.statusMessage, "Archived", "the triage said nothing")
        XCTAssertEqual(c.statusAction?.title, "Undo Send",
                       "an unrelated triage action cancelled the undo window")
        c.undoSendTask?.cancel()
    }

    /// The button outliving the line that draws it is the other half of the same problem. The bar
    /// renders only while it has a message, and a triage confirmation fades in 1.2s against a hold of
    /// five to thirty, so a bar reading only `statusMessage` went blank with the Undo still live — the
    /// original defect, delayed rather than removed.
    func testTheOfferCarriesItsOwnLineSoItCanOutliveATriageConfirmation() async throws {
        let ob = FakeOutboxing()
        let c = MailboxCoordinator(store: try await store(), outbox: ob,
                                   statusDuration: .milliseconds(20))
        await c.start()
        await c.afterSend(.init(archiveThreadID: nil, archiveAccountID: nil, entryID: "e1", holdSeconds: 5))
        // A triage action replaces the line with one on the SHORT clock. That is the whole scenario:
        // the send's own line would otherwise last the hold.
        await c.select(item: .systemLabel(id: "INBOX", name: "Inbox"))
        await c.archive(.thread("T"))

        await c.statusClearTask?.value   // past the triage line (its own clear ran), inside the hold

        XCTAssertNil(c.statusMessage, "the triage line outlived its own duration")
        let action = try XCTUnwrap(c.statusAction, "the undo window ended early")
        XCTAssertEqual(action.message, "Message sent.")
        // `statusLine` is the rule the bar actually reads, and it is on the coordinator rather than
        // in the view body for exactly this reason: a rule that lives only in a view is invisible to
        // the suite, which is how the blank-bar-with-a-live-button state shipped once already.
        XCTAssertEqual(c.statusLine, "Message sent.",
                       "nothing left for the bar to draw, so the Undo would be invisible")
        c.undoSendTask?.cancel()
    }

    /// The bar draws the freshest message while there is one, and falls back to the button's own line
    /// only when there is not.
    func testTheFreshestMessageWinsWhileItLasts() async throws {
        let ob = FakeOutboxing()
        let c = try await coordinator(ob)
        await c.afterSend(.init(archiveThreadID: nil, archiveAccountID: nil, entryID: "e1", holdSeconds: 5))
        XCTAssertEqual(c.statusLine, "Message sent.")

        await c.select(item: .systemLabel(id: "INBOX", name: "Inbox"))
        await c.archive(.thread("T"))

        XCTAssertEqual(c.statusLine, "Archived", "the fallback overrode a live message")
        c.undoSendTask?.cancel()
    }

    func testAnEmptyBarStaysEmpty() async throws {
        let c = try await coordinator(FakeOutboxing())
        XCTAssertNil(c.statusLine)
    }

    /// The hold is what decides when an undo stops being offerable, so the hold's own task is what
    /// withdraws it. An earlier version gave the button a SECOND timer set to the same number, which
    /// made this unfailable: deleting the withdraw left the suite green because the duplicate timer
    /// cleared it anyway.
    func testTheHoldsOwnTaskWithdrawsTheOffer() async throws {
        let ob = FakeOutboxing()
        let c = try await coordinator(ob)
        await c.afterSend(.init(archiveThreadID: nil, archiveAccountID: nil, entryID: "e1", holdSeconds: 0.05))
        XCTAssertNotNil(c.statusAction)
        await c.undoSendTask?.value
        XCTAssertNil(c.statusAction, "the Undo stayed on offer after the message had gone")
    }

    // MARK: the coordinator half

    private func coordinator(_ ob: FakeOutboxing) async throws -> MailboxCoordinator {
        let c = MailboxCoordinator(store: try await store(), outbox: ob)
        await c.start()
        return c
    }

    /// Memory pass follow-up, 2026-12-04: a closed mailbox window's whole session stayed in memory until
    /// quit, one per reopen. The window now lets it go, but only once nothing is held for Undo, because a
    /// held send is sent by its coordinator's own timer. `heldSendsSettled` is that wait.
    func testHeldSendsSettledWaitsForEveryHoldAndReturnsAtOnceWithNone() async throws {
        let ob = FakeOutboxing()
        let c = try await coordinator(ob)
        let start = ContinuousClock.now
        await c.heldSendsSettled()
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(1), "nothing held: no wait")   // vs. 0.2 s and 0.4 s holds below

        await c.afterSend(.init(archiveThreadID: nil, archiveAccountID: nil, entryID: "e1", holdSeconds: 0.2))
        await c.afterSend(.init(archiveThreadID: nil, archiveAccountID: nil, entryID: "e2", holdSeconds: 0.4))
        await c.heldSendsSettled()
        XCTAssertTrue(c.heldSends.isEmpty, "returned while a send was still held")
        XCTAssertGreaterThanOrEqual(ContinuousClock.now - start, .milliseconds(400))
    }

    func testHeldSendsSettledReturnsWhenTheLastHeldSendIsUndone() async throws {
        let ob = FakeOutboxing()
        let c = try await coordinator(ob)
        await c.afterSend(.init(archiveThreadID: nil, archiveAccountID: nil, entryID: "e1", holdSeconds: 30))
        let settled = Task { await c.heldSendsSettled() }
        await c.undoSend("e1")
        await settled.value   // a hang here is the failure
        XCTAssertTrue(c.heldSends.isEmpty)
    }

    func testAHeldSendOffersUndo() async throws {
        let ob = FakeOutboxing()
        let c = try await coordinator(ob)
        await c.afterSend(.init(archiveThreadID: nil, archiveAccountID: nil, entryID: "e1", holdSeconds: 5))
        XCTAssertEqual(c.statusMessage, "Message sent.")
        XCTAssertEqual(c.statusAction?.title, "Undo Send")
        c.undoSendTask?.cancel()
    }

    /// With the setting off there is nothing to take back, so offering Undo would be a lie.
    func testAnUnheldSendOffersNothing() async throws {
        let ob = FakeOutboxing()
        let c = try await coordinator(ob)
        await c.afterSend(.init(archiveThreadID: nil, archiveAccountID: nil, entryID: "e1", holdSeconds: 0))
        XCTAssertNil(c.statusAction)
        // The load-bearing assertion, and the reason it is this one: arming with zero seconds shows a
        // bar that clears itself on the same turn, so `statusAction` comes back nil either way and an
        // assertion on it alone passes with the guard deleted. Whether the wake-up task was created
        // is decided synchronously.
        XCTAssertNil(c.undoSendTask, "a send with no hold armed an undo window anyway")
    }

    func testUndoTakesTheMessageBackAndSaysSo() async throws {
        let ob = FakeOutboxing()
        let c = try await coordinator(ob)
        await c.afterSend(.init(archiveThreadID: nil, archiveAccountID: nil, entryID: "e1", holdSeconds: 5))

        await c.undoSend("e1")

        XCTAssertEqual(ob.undone, "e1")
        XCTAssertEqual(c.statusMessage, "Send undone. The message is in Drafts.")
        XCTAssertNil(c.statusAction, "Undo stayed on offer after it had already been taken")
    }

    /// The answer comes from the store's atomic take-back, never from our own timer. The two disagree
    /// exactly when it matters: the user presses Undo as the hold expires.
    /// Final review I2: refused because another copy is open, the message is still queued and may
    /// still go; "Too late ... was sent" would be false.
    func testAnUndoRefusedBecauseAnotherCopyIsOpenSaysSoRatherThanTooLate() async throws {
        let ob = FakeOutboxing()
        ob.undoRefused = .refused(anotherCopy: true)
        let c = try await coordinator(ob)
        await c.afterSend(.init(archiveThreadID: nil, archiveAccountID: nil, entryID: "e1", holdSeconds: 5))
        await c.undoSend("e1")
        XCTAssertEqual(c.statusMessage, MailboxCoordinator.undoRefusedAnotherCopy)
    }

    func testAnUndoRefusedForAnotherReasonDoesNotClaimItWasSent() async throws {
        let ob = FakeOutboxing()
        ob.undoRefused = .refused(anotherCopy: false)
        let c = try await coordinator(ob)
        await c.afterSend(.init(archiveThreadID: nil, archiveAccountID: nil, entryID: "e1", holdSeconds: 5))
        await c.undoSend("e1")
        XCTAssertEqual(c.statusMessage, MailboxCoordinator.undoRefused)
    }

    func testAnUndoThatLostTheRaceIsReportedAsSuchRatherThanClaimed() async throws {
        let ob = FakeOutboxing()
        ob.undoSucceeds = false
        let c = try await coordinator(ob)
        await c.afterSend(.init(archiveThreadID: nil, archiveAccountID: nil, entryID: "e1", holdSeconds: 5))

        await c.undoSend("e1")

        XCTAssertEqual(c.statusMessage, "Too late to undo. The message was sent.")
    }

    // MARK: several held at once (founder, 2026-12-03: "do an undo for each send")

    private func held(_ id: String, to: String, subject: String, seconds: Double = 5) -> MailboxCoordinator.SendOutcome {
        .init(archiveThreadID: nil, archiveAccountID: nil, entryID: id, holdSeconds: seconds, to: to, subject: subject)
    }

    /// A second send inside the first one's hold used to take the first one's Undo away: the bar has
    /// one button, and arming it again replaced it. Each held send now keeps its own.
    func testTwoHeldSendsOfferAnUndoForEach() async throws {
        let ob = FakeOutboxing()
        let c = try await coordinator(ob)
        await c.afterSend(held("e1", to: "a@x.com", subject: "First"))
        await c.afterSend(held("e2", to: "b@y.com", subject: "Second"))

        let action = try XCTUnwrap(c.statusAction)
        XCTAssertEqual(action.title, "Undo Send")
        XCTAssertEqual(action.message, "2 messages sent.")
        XCTAssertEqual(action.choices.map(\.title), ["To b@y.com: Second", "To a@x.com: First"],
                       "one choice per held send, newest first")
        defer { c.heldSends.forEach { $0.task.cancel() } }

        // The OLDER one, through its own choice: the mapping from item to message is what matters.
        action.choices[1].run()
        for _ in 0..<2000 where ob.undone == nil { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(ob.undone, "e1", "the first message's choice took back some other message")

        let rest = try XCTUnwrap(c.statusAction, "undoing one took away the other's Undo")
        XCTAssertEqual(rest.message, "Message sent.")
        XCTAssertTrue(rest.choices.isEmpty, "one held send is a plain button, as before")
        XCTAssertEqual(c.heldSends.map(\.entryID), ["e2"])
    }

    /// Each hold wakes up for itself. A second send used to cancel the first one's wake-up, so the
    /// first message waited out the second one's hold (or the next poll) before it went.
    func testEachHoldEndsOnItsOwnClock() async throws {
        let ob = FakeOutboxing()
        let c = try await coordinator(ob)
        await c.afterSend(held("e1", to: "a@x.com", subject: "First", seconds: 0.05))
        await c.afterSend(held("e2", to: "b@y.com", subject: "Second", seconds: 30))
        defer { c.heldSends.forEach { $0.task.cancel() } }
        let first = try XCTUnwrap(c.heldSends.first { $0.entryID == "e1" }?.task)
        let flushesBefore = ob.flushes

        await first.value

        XCTAssertGreaterThan(ob.flushes, flushesBefore, "the first hold ended without sending its message")
        XCTAssertEqual(c.heldSends.map(\.entryID), ["e2"])
        XCTAssertEqual(c.statusAction?.message, "Message sent.", "the second send lost its Undo")
        XCTAssertTrue(c.statusAction?.choices.isEmpty ?? false)
    }

    // MARK: the Mac going to sleep (founder, 2026-12-20: held sends go out when the Mac sleeps)

    /// The hold is a client timer, so a lid closed inside it left the message unsent until the first
    /// flush after wake, maybe the next morning. Sleep now does what quitting does: every held message
    /// goes at once, past its hold, and its Undo is taken down, since it could no longer work.
    func testGoingToSleepSendsEveryHeldMessageNowAndTakesDownItsUndo() async throws {
        let ob = FakeOutboxing()
        let c = try await coordinator(ob)
        await c.afterSend(held("e1", to: "a@x.com", subject: "First", seconds: 30))
        await c.afterSend(held("e2", to: "b@y.com", subject: "Second", seconds: 30))
        let wakeUps = c.heldSends.map(\.task)
        defer { wakeUps.forEach { $0.cancel() } }
        c.syncStarted()

        c.syncAsleep(true)
        await c.sleepSendTask?.value

        XCTAssertEqual(ob.holdIgnoringFlushes, 1, "going to sleep left the held messages waiting out their hold")
        XCTAssertTrue(c.heldSends.isEmpty, "the held sends were still counted as held after they went")
        XCTAssertNotEqual(c.statusAction?.title, "Undo Send", "Undo Send stayed on offer for a message already sent")
        for task in wakeUps { await task.value }   // canceled: each ends at once, a hang here is the failure
    }

    /// Nothing held: sleep sends nothing early and leaves the bar alone. And waking is not sleeping.
    func testSleepWithNothingHeldAndWakingSendNothingPastAHold() async throws {
        let ob = FakeOutboxing()
        let c = try await coordinator(ob)
        c.syncStarted()
        c.syncAsleep(true)
        await c.sleepSendTask?.value
        XCTAssertEqual(ob.holdIgnoringFlushes, 0)

        await c.afterSend(held("e1", to: "a@x.com", subject: "First", seconds: 30))
        defer { c.heldSends.forEach { $0.task.cancel() } }
        c.syncAsleep(false)
        await c.sleepSendTask?.value
        XCTAssertEqual(ob.holdIgnoringFlushes, 0, "waking sent a held message before its hold ended")
        XCTAssertEqual(c.statusAction?.title, "Undo Send")
    }

    /// A choice with nothing to name it by still says which message it is.
    func testAChoiceWithNoRecipientOrSubjectStillReadsAsAMessage() async throws {
        XCTAssertEqual(MailboxCoordinator.heldSendTitle(to: "", subject: ""), "Message with no recipient")
        XCTAssertEqual(MailboxCoordinator.heldSendTitle(to: "a@x.com", subject: ""), "To a@x.com: (no subject)")
    }

    /// Send and Archive and Undo Send arrive together and must not interfere: the archive happens
    /// whether or not the send is held, and it happens immediately rather than waiting out the hold.
    func testAHeldSendStillArchivesRightAway() async throws {
        let ob = FakeOutboxing()
        let c = try await coordinator(ob)
        await c.select(item: .systemLabel(id: "INBOX", name: "Inbox"))
        XCTAssertEqual(c.list.rows.count, 1)

        await c.afterSend(.init(archiveThreadID: "T", archiveAccountID: Account.migratedID, entryID: "e1", holdSeconds: 5))

        XCTAssertTrue(c.list.rows.isEmpty, "Send and Archive waited for the undo window to expire")
        c.undoSendTask?.cancel()
    }
}
