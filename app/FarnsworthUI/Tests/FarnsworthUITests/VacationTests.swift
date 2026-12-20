import XCTest
@testable import FarnsworthUI
import MailStore

/// Gmail's `users.settings.updateVacation` is a full PUT, so every rule here is about not destroying
/// something the form never showed (GRE-207 / GRE-184).
final class VacationRulesTests: XCTestCase {
    private func saved(body: String = "Back Monday.", html: String? = nil) -> VacationAutoReply {
        VacationAutoReply(enabled: true, subject: "Away", body: body,
                          restrictToContacts: true, bodyHTML: html)
    }

    func testASaveCarriesThroughTheHTMLWhenTheMessageWasNotTouched() {
        let loaded = saved(html: "<p>Back <b>Monday</b>.</p>")
        var draft = loaded
        draft.enabled = false                      // a different field entirely

        let out = VacationRules.payload(draft: draft, loaded: loaded)

        XCTAssertEqual(out.bodyHTML, "<p>Back <b>Monday</b>.</p>",
                       "turning the responder off threw away the formatting of its message")
        XCTAssertFalse(out.enabled)
    }

    /// The failure this prevents is invisible from inside the app: Gmail PREFERS the HTML body, so
    /// putting it back unedited would show the new message in Settings and send the old one to
    /// everyone who writes.
    func testEditingTheMessageDropsTheHTMLGmailWouldHaveSentInstead() {
        let loaded = saved(html: "<p>Back Monday.</p>")
        var draft = loaded
        draft.body = "Back in two weeks."

        XCTAssertNil(VacationRules.payload(draft: draft, loaded: loaded).bodyHTML)
    }

    func testAResponderWithNoHTMLIsUnaffected() {
        let loaded = saved()
        var draft = loaded
        draft.body = "Changed."
        XCTAssertNil(VacationRules.payload(draft: draft, loaded: loaded).bodyHTML)
    }

    /// A message written in Gmail web can exist as HTML alone. An editor would show an empty box, and
    /// saving that box would replace a real auto-reply with a blank one.
    func testAMessageThatExistsOnlyAsHTMLCannotBeEdited() {
        XCTAssertFalse(VacationRules.canEditMessage(saved(body: "", html: "<p>Away.</p>")))
    }

    func testAMessageWithBothFormsCanBeEdited() {
        XCTAssertTrue(VacationRules.canEditMessage(saved(html: "<p>Back Monday.</p>")))
    }

    func testAPlainTextOnlyMessageCanBeEdited() {
        XCTAssertTrue(VacationRules.canEditMessage(saved()))
    }

    func testAnEmptyResponderCanBeEdited() {
        XCTAssertTrue(VacationRules.canEditMessage(VacationAutoReply()))
    }

    /// Gmail will happily auto-reply with nothing at all. There is no reason to help it.
    func testTurningItOnWithNothingToSendIsRefused() {
        let draft = VacationAutoReply(enabled: true)
        XCTAssertEqual(VacationRules.blocker(draft),
                       "Add a subject or a message before turning the responder on.")
    }

    func testAnEmptyResponderThatIsOFFIsFine() {
        XCTAssertNil(VacationRules.blocker(VacationAutoReply(enabled: false)))
    }

    func testASubjectAloneIsEnoughToSend() {
        XCTAssertNil(VacationRules.blocker(VacationAutoReply(enabled: true, subject: "Away")))
    }

    func testAMessageAloneIsEnoughToSend() {
        XCTAssertNil(VacationRules.blocker(VacationAutoReply(enabled: true, body: "Away.")))
    }

    /// The HTML-only responder is not empty; it is one we cannot edit. Refusing to save it would
    /// strand the user with a responder they can neither change nor turn off.
    func testAnHTMLOnlyMessageCountsAsSomethingToSend() {
        XCTAssertNil(VacationRules.blocker(VacationAutoReply(enabled: true, bodyHTML: "<p>Away.</p>")))
    }

    func testAScheduleThatEndsBeforeItStartsIsRefused() {
        let start = Date(timeIntervalSince1970: 2_000_000)
        let draft = VacationAutoReply(enabled: true, subject: "Away",
                                      start: start, end: start.addingTimeInterval(-86_400))
        XCTAssertEqual(VacationRules.blocker(draft), "The last day is before the first day.")
    }

    func testAScheduleInOrderIsFine() {
        let start = Date(timeIntervalSince1970: 2_000_000)
        let draft = VacationAutoReply(enabled: true, subject: "Away",
                                      start: start, end: start.addingTimeInterval(86_400))
        XCTAssertNil(VacationRules.blocker(draft))
    }

    func testAnOpenEndedScheduleIsFine() {
        let draft = VacationAutoReply(enabled: true, subject: "Away",
                                      start: Date(timeIntervalSince1970: 2_000_000))
        XCTAssertNil(VacationRules.blocker(draft))
    }
}

/// The responder's window in DAYS (2026-12-18 review, report 10 finding 1). Gmail replies only to mail
/// received before `end`, so the end of a last day is the midnight after it.
final class VacationDaysTests: XCTestCase {
    private func calendar(_ zone: String) -> Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: zone)!
        return c
    }
    private func at(_ y: Int, _ m: Int, _ d: Int, _ h: Int = 0, _ min: Int = 0, in c: Calendar) -> Date {
        c.date(from: DateComponents(year: y, month: m, day: d, hour: h, minute: min))!
    }
    private let zones = ["America/Los_Angeles", "UTC", "Europe/London", "Asia/Kolkata", "Asia/Tokyo",
                         "Pacific/Kiritimati", "Africa/Cairo", "America/Havana"]

    func testTheWholeLastDayIsCovered() {
        for zone in zones {
            let c = calendar(zone)
            var reply = VacationAutoReply()
            reply.setFirstDay(at(2026, 12, 20, 15, in: c), in: c)
            reply.setLastDay(at(2026, 12, 27, 15, in: c), in: c)
            XCTAssertEqual(reply.start, at(2026, 12, 20, in: c), zone)
            XCTAssertEqual(reply.end, at(2026, 12, 28, in: c), "\(zone): mail on the last day gets no reply")
            XCTAssertEqual(reply.firstDay(in: c), at(2026, 12, 20, in: c), zone)
            XCTAssertEqual(reply.lastDay(in: c), at(2026, 12, 27, in: c), zone)
        }
    }

    /// Every day of 2026 and 2027, so every clock change in these zones is one of them (Cairo and Havana
    /// change at midnight, so a day there can begin at 01:00).
    func testEveryDayRoundTripsAcrossClockChanges() {
        for zone in zones {
            let c = calendar(zone)
            var noon = at(2026, 1, 1, 12, in: c)
            for _ in 0..<730 {
                var reply = VacationAutoReply()
                reply.setFirstDay(noon, in: c)
                reply.setLastDay(noon, in: c)
                XCTAssertEqual(reply.firstDay(in: c), c.startOfDay(for: noon), zone)
                XCTAssertEqual(reply.lastDay(in: c), c.startOfDay(for: noon), zone)
                XCTAssertEqual(reply.end.map { $0.addingTimeInterval(-1) }.map(c.startOfDay(for:)), c.startOfDay(for: noon))
                XCTAssertLessThan(reply.start!, reply.end!)
                noon = c.date(byAdding: .day, value: 1, to: noon)!
            }
        }
    }

    func testTheSuggestedLastDayIsAWeekLaterAcrossAClockChange() {
        let c = calendar("America/Los_Angeles")
        var reply = VacationAutoReply()
        reply.setFirstDay(at(2026, 10, 30, in: c), in: c)
        XCTAssertEqual(reply.suggestedLastDay(in: c), at(2026, 11, 6, in: c))
    }

    /// The assumption about Gmail's web form: midnight UTC means that UTC day.
    func testMidnightUTCReadsAsThatDayInEveryZone() {
        let utc = calendar("UTC")
        let reply = VacationAutoReply(start: at(2026, 12, 20, in: utc), end: at(2026, 12, 28, in: utc))
        for zone in zones {
            let c = calendar(zone)
            XCTAssertEqual(reply.firstDay(in: c), at(2026, 12, 20, in: c), zone)
            XCTAssertEqual(reply.lastDay(in: c), at(2026, 12, 27, in: c), zone)
        }
    }

    func testAnEndAtTheLastMinuteOfADayIsThatDay() {
        let c = calendar("America/Los_Angeles")
        let reply = VacationAutoReply(end: at(2026, 12, 27, 23, 59, in: c))
        XCTAssertEqual(reply.lastDay(in: c), at(2026, 12, 27, in: c))
    }

    func testPickingTheDayAlreadyShownMovesNothing() {
        let utc = calendar("UTC"), here = calendar("America/Los_Angeles")
        let saved = VacationAutoReply(start: at(2026, 12, 20, in: utc), end: at(2026, 12, 28, in: utc))
        var reply = saved
        reply.setFirstDay(reply.firstDay(in: here)!, in: here)
        reply.setLastDay(reply.lastDay(in: here)!, in: here)
        XCTAssertEqual(reply, saved, "opening and confirming the same dates rewrote what Gmail holds")
    }

    func testAOneDayAbsenceIsAllowed() {
        var reply = VacationAutoReply(enabled: true, subject: "Away")
        reply.setFirstDay(Date())
        reply.setLastDay(Date())
        XCTAssertNil(VacationRules.blocker(reply))
    }
}

private final class FakeVacation: VacationResponding, @unchecked Sendable {
    var stored: VacationAutoReply
    /// What Gmail is told to store. The point of most of these tests.
    private(set) var written: [VacationAutoReply] = []
    var getThrows = false
    var updateThrows = false
    /// Gmail's answer can differ from what was sent (it normalises, and it is the authority).
    var answersWith: VacationAutoReply?

    init(stored: VacationAutoReply) { self.stored = stored }

    struct Refused: LocalizedError { var errorDescription: String? { "Gmail said no." } }

    func get(accountId: String) async throws -> VacationAutoReply {
        if getThrows { throw Refused() }
        return stored
    }

    @discardableResult
    func update(_ reply: VacationAutoReply, accountId: String) async throws -> VacationAutoReply {
        if updateThrows { throw Refused() }
        written.append(reply)
        stored = answersWith ?? reply
        return stored
    }
}

@MainActor
final class VacationModelTests: XCTestCase {
    private func away() -> VacationAutoReply {
        VacationAutoReply(enabled: true, subject: "Away", body: "Back Monday.",
                          restrictToContacts: true, bodyHTML: "<p>Back Monday.</p>")
    }

    /// The headline hazard. A full PUT assembled before Gmail has answered would write a default
    /// responder over a real one, so the form cannot save at all until the load lands.
    func testItCannotSaveBeforeGmailHasAnswered() {
        let model = VacationModel(accountId: "a")
        model.draft = VacationAutoReply(enabled: true, subject: "Away")
        XCTAssertEqual(model.phase, .loading)
        XCTAssertFalse(model.canSave)
    }

    /// And a read that FAILED is when a write is most dangerous, because there is nothing to merge
    /// the form into. Save stays off rather than falling back to the form alone.
    func testAFailedLoadLeavesNothingToSaveOver() async {
        let fake = FakeVacation(stored: away())
        fake.getThrows = true
        let model = VacationModel(accountId: "a")

        await model.load(from: fake)

        XCTAssertEqual(model.phase, .failed("Gmail said no."))
        model.draft = VacationAutoReply(enabled: true, subject: "Anything")
        XCTAssertFalse(model.canSave)
        await model.save(to: fake)
        XCTAssertEqual(fake.written.count, 0, "it wrote a responder it had never read")
    }

    func testASaveSendsTheWholeResponderNotJustTheEdit() async {
        let fake = FakeVacation(stored: away())
        let model = VacationModel(accountId: "a")
        await model.load(from: fake)

        model.draft.enabled = false           // the one field the user touched
        await model.save(to: fake)

        XCTAssertEqual(fake.written.count, 1)
        let sent = try? XCTUnwrap(fake.written.first)
        XCTAssertEqual(sent?.subject, "Away", "the saved subject was dropped by a partial write")
        XCTAssertEqual(sent?.body, "Back Monday.")
        XCTAssertEqual(sent?.bodyHTML, "<p>Back Monday.</p>")
        XCTAssertTrue(sent?.restrictToContacts == true)
        XCTAssertFalse(sent?.enabled == true)
    }

    func testEditingTheMessageSendsItWithoutTheStaleHTML() async {
        let fake = FakeVacation(stored: away())
        let model = VacationModel(accountId: "a")
        await model.load(from: fake)

        model.draft.body = "Back in two weeks."
        await model.save(to: fake)

        XCTAssertNil(fake.written.first?.bodyHTML)
    }

    /// Gmail is the authority on what is saved, so its answer is what the form then shows and what
    /// the NEXT save merges against.
    func testTheServersAnswerBecomesTheNewBaseline() async {
        let fake = FakeVacation(stored: away())
        var normalised = away()
        normalised.subject = "Away (normalised by Gmail)"
        fake.answersWith = normalised
        let model = VacationModel(accountId: "a")
        await model.load(from: fake)

        model.draft.enabled = false
        await model.save(to: fake)

        XCTAssertEqual(model.draft, normalised)
        XCTAssertEqual(model.phase, .ready(normalised, accountId: "a"), "the next save would merge against a stale baseline")
        XCTAssertFalse(model.canSave, "it still thinks there is something to save")
    }

    func testAnUnchangedFormHasNothingToSave() async {
        let fake = FakeVacation(stored: away())
        let model = VacationModel(accountId: "a")
        await model.load(from: fake)
        XCTAssertFalse(model.canSave)
        await model.save(to: fake)
        XCTAssertEqual(fake.written.count, 0)
    }

    func testABlockedDraftIsNeverSent() async {
        let fake = FakeVacation(stored: VacationAutoReply())
        let model = VacationModel(accountId: "a")
        await model.load(from: fake)

        model.draft.enabled = true            // on, with nothing to send
        XCTAssertFalse(model.canSave)
        XCTAssertEqual(model.blocker, "Add a subject or a message before turning the responder on.")
        await model.save(to: fake)
        XCTAssertEqual(fake.written.count, 0)
    }

    /// A refused write must leave the user's edits where they are: retyping a vacation message
    /// because the network blinked is the worst possible answer.
    func testARefusedSaveKeepsTheEditsAndSaysWhy() async {
        let fake = FakeVacation(stored: away())
        let model = VacationModel(accountId: "a")
        await model.load(from: fake)
        model.draft.body = "Back in two weeks."
        fake.updateThrows = true

        await model.save(to: fake)

        XCTAssertEqual(model.saveError, "Gmail said no.")
        XCTAssertEqual(model.footerNote, .failed("Gmail said no."), "the form never said the save failed")
        XCTAssertEqual(model.draft.body, "Back in two weeks.")
        XCTAssertTrue(model.canSave, "the user could not try again")
        XCTAssertFalse(model.didSave)
    }

    func testAConfirmationDoesNotOutliveTheStateItConfirms() async {
        let fake = FakeVacation(stored: away())
        let model = VacationModel(accountId: "a")
        await model.load(from: fake)
        model.draft.enabled = false
        await model.save(to: fake)
        XCTAssertTrue(model.didSave)

        model.edited()

        XCTAssertFalse(model.didSave, "\"Saved\" was still showing over an unsaved edit")
    }

    func testAnHTMLOnlyResponderRefusesTheMessageBoxButNotTheRest() async {
        let fake = FakeVacation(stored: VacationAutoReply(enabled: true, subject: "Away",
                                                          bodyHTML: "<p>Away.</p>"))
        let model = VacationModel(accountId: "a")
        await model.load(from: fake)

        XCTAssertFalse(model.canEditMessage)
        model.draft.enabled = false
        XCTAssertTrue(model.canSave, "the user could not even turn off a responder they cannot edit")
    }
}

/// Returning to the Vacation tab must not throw away unsaved work (founder, 2026-09-23).
@MainActor
final class VacationReloadTests: XCTestCase {
    private func away() -> VacationAutoReply {
        VacationAutoReply(enabled: true, subject: "Away", body: "Back Monday.")
    }

    private final class CountingVacation: VacationResponding, @unchecked Sendable {
        var stored: VacationAutoReply
        private(set) var reads = 0
        var failFirst = false
        init(stored: VacationAutoReply) { self.stored = stored }
        struct Refused: LocalizedError { var errorDescription: String? { "Gmail said no." } }
        func get(accountId: String) async throws -> VacationAutoReply {
            reads += 1
            if failFirst { failFirst = false; throw Refused() }
            return stored
        }
        @discardableResult
        func update(_ reply: VacationAutoReply, accountId: String) async throws -> VacationAutoReply { stored = reply; return reply }
    }

    func testTheFirstShowingReadsFromGmail() async throws {
        let fake = CountingVacation(stored: away())
        let model = VacationModel(accountId: "a")
        await model.loadIfNeeded(from: fake)
        XCTAssertEqual(fake.reads, 1)
        XCTAssertEqual(model.phase, .ready(away(), accountId: "a"))
    }

    /// The pane's `.task` fires on every return to the tab. A plain `load` there would refetch over
    /// the user's edits and replace them with the server's answer, silently.
    func testReturningToTheTabDoesNotRefetchOverUnsavedEdits() async throws {
        let fake = CountingVacation(stored: away())
        let model = VacationModel(accountId: "a")
        await model.loadIfNeeded(from: fake)
        model.draft.body = "Back in two weeks."

        await model.loadIfNeeded(from: fake)   // the tab was shown again

        XCTAssertEqual(fake.reads, 1, "it read Gmail again and overwrote the edit")
        XCTAssertEqual(model.draft.body, "Back in two weeks.")
    }

    /// A FAILED read holds no baseline, so it is still worth retrying — otherwise a blip would leave
    /// the pane permanently unable to load.
    func testAFailedReadIsRetriedOnTheNextShowing() async throws {
        let fake = CountingVacation(stored: away())
        fake.failFirst = true
        let model = VacationModel(accountId: "a")
        await model.loadIfNeeded(from: fake)
        XCTAssertEqual(model.phase, .failed("Gmail said no."))

        await model.loadIfNeeded(from: fake)

        XCTAssertEqual(fake.reads, 2)
        XCTAssertEqual(model.phase, .ready(away(), accountId: "a"))
    }

    // MARK: telling the user it is not saved

    func testAnUntouchedFormHasNothingUnsaved() async throws {
        let model = VacationModel(accountId: "a")
        await model.loadIfNeeded(from: CountingVacation(stored: away()))
        XCTAssertFalse(model.hasUnsavedChanges)
    }

    func testAnEditedFormSaysItIsUnsaved() async throws {
        let model = VacationModel(accountId: "a")
        await model.loadIfNeeded(from: CountingVacation(stored: away()))
        model.draft.subject = "Back later"
        XCTAssertTrue(model.hasUnsavedChanges)
    }

    /// The distinction that matters, and the reason this is not just `canSave`: a draft that is dirty
    /// AND blocked still holds unsaved work, and reporting it as saved is how that work gets lost.
    func testABlockedFormIsStillUnsaved() async throws {
        let model = VacationModel(accountId: "a")
        await model.loadIfNeeded(from: CountingVacation(stored: VacationAutoReply()))
        model.draft.enabled = true            // on, with nothing to send

        XCTAssertFalse(model.canSave)
        XCTAssertNotNil(model.blocker)
        XCTAssertTrue(model.hasUnsavedChanges)
    }

    func testSavingClearsTheUnsavedState() async throws {
        let fake = CountingVacation(stored: away())
        let model = VacationModel(accountId: "a")
        await model.loadIfNeeded(from: fake)
        model.draft.subject = "Back later"

        await model.save(to: fake)

        XCTAssertFalse(model.hasUnsavedChanges)
    }

    func testNothingIsUnsavedBeforeGmailHasAnswered() {
        let model = VacationModel(accountId: "a")
        model.draft.subject = "typed before the load landed"
        XCTAssertFalse(model.hasUnsavedChanges, "there is no baseline to be different from yet")
    }
}

/// Gmail keeps one responder per mailbox, and this pane used to read and write the FIRST account's
/// whichever mailbox the user meant (founder, 2026-09-29). Every test here has two accounts with
/// DIFFERENT responders, since one account, or two alike, cannot tell which one was written.
@MainActor
final class VacationPerAccountTests: XCTestCase {
    private actor TwoMailboxes: VacationResponding {
        var stored: [String: VacationAutoReply]
        private(set) var writes: [String] = []
        /// Holds a read for this account until `release()`, to overtake it with another.
        private var holdReadsFor: String?
        private var held: CheckedContinuation<Void, Never>?
        private(set) var isHolding = false

        init(_ stored: [String: VacationAutoReply]) { self.stored = stored }

        func get(accountId: String) async throws -> VacationAutoReply {
            if accountId == holdReadsFor {
                isHolding = true
                await withCheckedContinuation { held = $0 }
            }
            return stored[accountId] ?? VacationAutoReply()
        }

        @discardableResult
        func update(_ reply: VacationAutoReply, accountId: String) async throws -> VacationAutoReply {
            writes.append(accountId)
            stored[accountId] = reply
            return reply
        }

        func hold(_ id: String) { holdReadsFor = id }
        func release() { held?.resume(); held = nil }
    }

    private let work = VacationAutoReply(enabled: true, subject: "Out of office", body: "Back Monday.")
    private let home = VacationAutoReply(enabled: false, subject: "", body: "")
    private let accounts = [Account(id: "work", email: "me@work.com"),
                            Account(id: "home", email: "me@home.com")]

    private func model(_ gmail: TwoMailboxes) async -> VacationModel {
        let m = VacationModel()
        m.adopt(accounts: accounts)
        await m.loadIfNeeded(from: gmail)
        return m
    }

    func testItOpensOnTheFirstAccountAndReadsThatAccountsResponder() async {
        let gmail = TwoMailboxes(["work": work, "home": home])
        let m = await model(gmail)
        XCTAssertEqual(m.accountId, "work")
        XCTAssertEqual(m.phase, .ready(work, accountId: "work"))
    }

    func testPickingAnotherAccountShowsItsOwnResponder() async {
        let gmail = TwoMailboxes(["work": work, "home": home])
        let m = await model(gmail)

        await m.selectAccount("home", from: gmail)

        XCTAssertEqual(m.draft, home, "the form still showed the first account's responder")
    }

    /// The headline defect: a save must reach the mailbox the form is showing.
    func testASaveWritesThePickedAccountAndLeavesTheOtherAlone() async {
        let gmail = TwoMailboxes(["work": work, "home": home])
        let m = await model(gmail)
        await m.selectAccount("home", from: gmail)

        m.draft.enabled = true
        m.draft.subject = "Travelling"
        await m.save(to: gmail)

        let written = await gmail.writes
        XCTAssertEqual(written, ["home"])
        let workNow = await gmail.stored["work"]
        XCTAssertEqual(workNow, work, "the other mailbox's responder was touched")
    }

    /// A read overtaken by a switch must not land under the new account's name: the form would show
    /// (and a save would PUT) the first mailbox's responder into the second.
    func testALateReadForThePreviousAccountIsDropped() async throws {
        let gmail = TwoMailboxes(["work": work, "home": home])
        await gmail.hold("work")
        let m = VacationModel()
        m.adopt(accounts: accounts)
        let slow = Task { await m.loadIfNeeded(from: gmail) }
        while !(await gmail.isHolding) { await Task.yield() }

        await m.selectAccount("home", from: gmail)
        await gmail.release()
        await slow.value

        XCTAssertEqual(m.phase, .ready(home, accountId: "home"))
        XCTAssertEqual(m.draft, home)
    }

    func testARemovedAccountFallsToTheFirstOneLeft() async {
        let gmail = TwoMailboxes(["work": work, "home": home])
        let m = await model(gmail)
        await m.selectAccount("home", from: gmail)

        m.adopt(accounts: [accounts[0]])
        await m.loadIfNeeded(from: gmail)

        XCTAssertEqual(m.phase, .ready(work, accountId: "work"))
    }

    /// Re-reading the account list on every showing of the tab must not throw away edits.
    func testTheSameAccountListKeepsTheEdits() async {
        let gmail = TwoMailboxes(["work": work, "home": home])
        let m = await model(gmail)
        m.draft.subject = "Edited"

        m.adopt(accounts: accounts)
        await m.loadIfNeeded(from: gmail)

        XCTAssertEqual(m.draft.subject, "Edited")
    }

    func testNothingLoadsBeforeTheAccountsAreKnown() async {
        let gmail = TwoMailboxes(["work": work])
        let m = VacationModel()
        await m.loadIfNeeded(from: gmail)
        XCTAssertEqual(m.phase, .loading)
        m.draft.enabled = true
        XCTAssertFalse(m.canSave)
    }
}
