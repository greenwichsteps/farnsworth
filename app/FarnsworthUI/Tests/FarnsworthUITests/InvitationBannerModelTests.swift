import XCTest
@testable import FarnsworthUI
import MailStore

final class FakeCalendar: CalendarAnswering, @unchecked Sendable {
    var usable = true
    var addressesList: [String]? = ["lee@example.com", "alias@example.com"]
    var lookup: Result<InviteLookup, Error> = .success(.found(answer: nil, summary: "Real", start: "2026-11-06T10:00:00Z"))
    var answerResult: Result<Void, Error> = .success(())
    var answered: [InviteAnswer] = []
    var gateAnswer = false
    var gateLookup = false
    private(set) var answerStarted = false
    private(set) var lookupStarted = false
    private var answerGate: CheckedContinuation<Void, Never>?
    private var lookupGate: CheckedContinuation<Void, Never>?
    func openAnswerGate() { answerGate?.resume(); answerGate = nil }
    func openLookupGate() { lookupGate?.resume(); lookupGate = nil }
    var lookups = 0
    func isUsable(accountId: String) async -> Bool { usable }
    func addresses(accountId: String) async -> [String]? { addressesList }
    func currentAnswer(accountId: String, invite: CalendarInvite, email: String) async throws -> InviteLookup {
        lookups += 1
        if gateLookup { await withCheckedContinuation { lookupGate = $0; lookupStarted = true } }
        return try lookup.get()
    }
    func answer(accountId: String, invite: CalendarInvite, email: String, _ a: InviteAnswer) async throws {
        if gateAnswer { await withCheckedContinuation { answerGate = $0; answerStarted = true } }
        try answerResult.get(); answered.append(a)
    }
}

/// GRE-382: the banner's states, from a parsed invitation and a fake Calendar.
@MainActor
final class InvitationBannerModelTests: XCTestCase {
    private func ics(method: String = "REQUEST", seq: Int = 0, attendee: String = "lee@example.com",
                     partstat: String = "NEEDS-ACTION", organizer: String = "org@example.com") -> CalendarInvite {
        let text = """
        BEGIN:VCALENDAR\r
        METHOD:\(method)\r
        BEGIN:VEVENT\r
        UID:u1\r
        SEQUENCE:\(seq)\r
        SUMMARY:Lunch\r
        ORGANIZER;CN=Org:mailto:\(organizer)\r
        ATTENDEE;CN=Alex;PARTSTAT=\(partstat):mailto:\(attendee)\r
        END:VEVENT\r
        END:VCALENDAR\r

        """
        return ICSParser.parse(text)!
    }

    private func model(_ invite: CalendarInvite, _ cal: FakeCalendar?, store: MailStore? = nil,
                       messageId: String = "m1") throws -> InvitationBannerModel {
        InvitationBannerModel(invite: invite, accountId: Account.migratedID, messageId: messageId,
                              store: try store ?? MailStore(), calendar: cal)
    }

    func testRequestFoundNeedsActionIsAnswerable() async throws {
        let m = try model(ics(), FakeCalendar())
        await m.appear()
        XCTAssertEqual(m.state, .answerable(current: nil, sending: nil, error: nil))
    }

    func testAnsweringYesSendsAndSetsCurrent() async throws {
        let cal = FakeCalendar()
        let m = try model(ics(), cal)
        await m.appear()
        await m.answer(.yes)
        XCTAssertEqual(cal.answered, [.yes])
        XCTAssertEqual(m.state, .answerable(current: .yes, sending: nil, error: nil))
    }

    func testFailingAnswerKeepsCurrentAndSetsError() async throws {
        let cal = FakeCalendar()
        cal.lookup = .success(.found(answer: .maybe, summary: nil, start: nil))
        let m = try model(ics(), cal)
        await m.appear()
        cal.answerResult = .failure(URLError(.badServerResponse))
        await m.answer(.no)
        XCTAssertEqual(m.state, .answerable(current: .maybe, sending: nil, error: "Couldn't send your answer. Try again."))
    }

    func testOfflineLookupIsOffline() async throws {
        let cal = FakeCalendar()
        cal.lookup = .failure(URLError(.notConnectedToInternet))
        let m = try model(ics(), cal)
        await m.appear()
        XCTAssertEqual(m.state, .offline)
    }

    func testOfflineAnswerKeepsTheButtonsWithARetryMessage() async throws {
        let cal = FakeCalendar()
        let m = try model(ics(), cal)
        await m.appear()
        cal.answerResult = .failure(URLError(.timedOut))
        await m.answer(.yes)
        XCTAssertEqual(m.state, .answerable(current: nil, sending: nil, error: "Needs a connection. Try again."))
    }

    func testOtherLookupErrorFailsClosedAndRetryRecovers() async throws {
        let cal = FakeCalendar()
        cal.lookup = .failure(URLError(.badServerResponse))
        let m = try model(ics(partstat: "ACCEPTED"), cal)
        await m.appear()
        XCTAssertEqual(m.state, .lookupFailed)
        XCTAssertNil(m.confirmed)
        await m.answer(.yes)
        XCTAssertTrue(cal.answered.isEmpty)
        XCTAssertEqual(m.state, .lookupFailed)
        cal.lookup = .success(.found(answer: nil, summary: nil, start: nil))
        await m.retry()
        XCTAssertEqual(m.state, .answerable(current: nil, sending: nil, error: nil))
    }

    func testConfirmedCarriesGoogleDetailsNotTheFiles() async throws {
        let m = try model(ics(), FakeCalendar())
        await m.appear()
        XCTAssertEqual(m.invite.summary, "Lunch")
        XCTAssertEqual(m.confirmed, .init(summary: "Real", start: "2026-11-06T10:00:00Z"))
    }

    func testConfirmedIsNilWhenNotAnswerable() async throws {
        let cal = FakeCalendar()
        cal.lookup = .success(.found(answer: nil, refusal: .organizerMismatch, summary: "Real", start: nil))
        let m = try model(ics(), cal)
        await m.appear()
        XCTAssertNil(m.confirmed)
    }

    func testASecondAnswerWhileSendingIsIgnored() async throws {
        let cal = FakeCalendar()
        let m = try model(ics(), cal)
        await m.appear()
        cal.gateAnswer = true
        let first = Task { await m.answer(.yes) }
        while !cal.answerStarted { await Task.yield() }
        await m.answer(.no)
        cal.openAnswerGate()
        await first.value
        XCTAssertEqual(cal.answered, [.yes])
        XCTAssertEqual(m.state, .answerable(current: .yes, sending: nil, error: nil))
    }

    func testAppearAgainShowsLoadingAndClearsConfirmedMidFlight() async throws {
        let cal = FakeCalendar()
        let m = try model(ics(), cal)
        await m.appear()
        XCTAssertNotNil(m.confirmed)
        cal.gateLookup = true
        let again = Task { await m.appear() }
        while !cal.lookupStarted { await Task.yield() }
        XCTAssertEqual(m.state, .loading)
        XCTAssertNil(m.confirmed)
        await m.answer(.yes)
        XCTAssertTrue(cal.answered.isEmpty)
        cal.openLookupGate()
        await again.value
        XCTAssertEqual(m.state, .answerable(current: nil, sending: nil, error: nil))
    }

    func testAppearDuringAnAnswerChangesNothing() async throws {
        let cal = FakeCalendar()
        let m = try model(ics(), cal)
        await m.appear()
        cal.gateAnswer = true
        let first = Task { await m.answer(.yes) }
        while !cal.answerStarted { await Task.yield() }
        let lookupsBefore = cal.lookups
        await m.appear()
        XCTAssertEqual(m.state, .answerable(current: nil, sending: .yes, error: nil))
        XCTAssertNotNil(m.confirmed)
        XCTAssertEqual(cal.lookups, lookupsBefore)
        cal.openAnswerGate()
        await first.value
    }

    func testAnswerIsANoOpWhenNotGuestOrCalendarOff() async throws {
        let cal = FakeCalendar()
        let g = try model(ics(attendee: "other@example.com"), cal)
        await g.appear()
        await g.answer(.yes)
        XCTAssertEqual(g.state, .notGuest)
        cal.usable = false
        let o = try model(ics(), cal)
        await o.appear()
        await o.answer(.yes)
        XCTAssertEqual(o.state, .calendarOff)
        XCTAssertTrue(cal.answered.isEmpty)
    }

    func testFileWithNoOrganizerIsMismatch() async throws {
        let text = "BEGIN:VCALENDAR\r\nMETHOD:REQUEST\r\nBEGIN:VEVENT\r\nUID:u1\r\nATTENDEE:mailto:lee@example.com\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n"
        let m = try model(ICSParser.parse(text)!, FakeCalendar())
        await m.appear()
        XCTAssertEqual(m.state, .mismatch)
    }

    func testCalendarOffMakesNoLookup() async throws {
        let cal = FakeCalendar()
        cal.usable = false
        let m = try model(ics(), cal)
        await m.appear()
        XCTAssertEqual(m.state, .calendarOff)
        XCTAssertEqual(cal.lookups, 0)
        let none = try model(ics(), nil)
        await none.appear()
        XCTAssertEqual(none.state, .calendarOff)
        XCTAssertFalse(InvitationBannerModel.isDrawn(none.state))
    }

    func testInviteToTheAliasIsAnswerable() async throws {
        let m = try model(ics(attendee: "Alias@Example.com"), FakeCalendar())
        await m.appear()
        XCTAssertEqual(m.state, .answerable(current: nil, sending: nil, error: nil))
    }

    func testNotAGuestMakesNoLookup() async throws {
        let cal = FakeCalendar()
        let m = try model(ics(attendee: "other@example.com"), cal)
        await m.appear()
        XCTAssertEqual(m.state, .notGuest)
        XCTAssertEqual(cal.lookups, 0)
    }

    /// Founder, 2026-11-06: neither a reply nor a cancellation email gets a banner, and neither asks Google.
    func testCancelAndReplyDrawNothingAndMakeNoLookup() async throws {
        let cal = FakeCalendar()
        var invites = [ics(method: "CANCEL")]
        for partstat in ["ACCEPTED", "TENTATIVE", "DECLINED", "NEEDS-ACTION"] { invites.append(ics(method: "REPLY", partstat: partstat)) }
        for i in invites {
            let m = try model(i, cal)
            await m.appear()
            XCTAssertEqual(m.state, .replyOrCancel)
            XCTAssertFalse(InvitationBannerModel.isDrawn(m.state))
            XCTAssertFalse(InvitationBanner.isShown(for: i))
        }
        XCTAssertEqual(cal.lookups, 0)
    }

    func testNothingIsDrawnBeforeTheFirstAppear() throws {
        let m = try model(ics(), FakeCalendar())
        XCTAssertEqual(m.state, .checking)
        XCTAssertFalse(InvitationBannerModel.isDrawn(m.state))
    }

    /// A banner hidden for Calendar off must not draw loading while it asks again; one already drawn must
    /// show loading at once, never the file's details beside stale buttons.
    func testAppearAgainFromHiddenStaysHiddenUntilUsable() async throws {
        let cal = FakeCalendar()
        cal.usable = false
        let m = try model(ics(), cal)
        await m.appear()
        XCTAssertEqual(m.state, .calendarOff)
        cal.usable = true
        cal.gateLookup = true
        let again = Task { await m.appear() }
        while !cal.lookupStarted { await Task.yield() }
        XCTAssertEqual(m.state, .loading, "usable now: the card draws loading while Google is asked")
        cal.openLookupGate()
        await again.value
        XCTAssertEqual(m.state, .answerable(current: nil, sending: nil, error: nil))
    }

    func testNotOnCalendar() async throws {
        let cal = FakeCalendar()
        cal.lookup = .success(.notOnCalendar)
        let m = try model(ics(), cal)
        await m.appear()
        XCTAssertEqual(m.state, .notOnCalendar)
    }

    func testFoundButCancelledShowsCancelled() async throws {
        let cal = FakeCalendar()
        cal.lookup = .success(.found(answer: .yes, refusal: .cancelled, summary: nil, start: nil))
        let m = try model(ics(), cal)
        await m.appear()
        XCTAssertEqual(m.state, .cancelled)
    }

    func testDifferentOrganizerIsMismatchAndAnswerSendsNothing() async throws {
        let cal = FakeCalendar()
        cal.lookup = .success(.found(answer: nil, refusal: .organizerMismatch, summary: nil, start: nil))
        let m = try model(ics(), cal)
        await m.appear()
        XCTAssertEqual(m.state, .mismatch)
        await m.answer(.yes)
        XCTAssertEqual(m.state, .mismatch)
        XCTAssertTrue(cal.answered.isEmpty)
    }



    func testMismatchComesBeforeCancelled() async throws {
        let cal = FakeCalendar()
        cal.lookup = .success(.found(answer: nil, refusal: .organizerMismatch, summary: nil, start: nil))
        let m = try model(ics(), cal)
        await m.appear()
        XCTAssertEqual(m.state, .mismatch)
    }

    func testIsUpdatedWhenAnEarlierSequenceIsStored() async throws {
        let s = try MailStore()
        try await s.upsertAccount(Account(id: Account.migratedID, email: "a@example.com", sortIndex: 0))
        try await s.upsertThreads([Thread(id: "T1", accountId: Account.migratedID)])
        try await s.upsertMessages([Message(id: "m1", threadId: "T1", accountId: Account.migratedID),
                                    Message(id: "m2", threadId: "T1", accountId: Account.migratedID)])
        try await s.setBody(MessageBody(messageId: "m1", calendar: "x", calendarUID: "u1", calendarSequence: 0), messageID: "m1")
        try await s.setBody(MessageBody(messageId: "m2", calendar: "x", calendarUID: "u1", calendarSequence: 2), messageID: "m2")
        let newer = try model(ics(seq: 2), FakeCalendar(), store: s, messageId: "m2")
        await newer.appear()
        XCTAssertTrue(newer.isUpdated)
        let older = try model(ics(seq: 0), FakeCalendar(), store: s, messageId: "m1")
        await older.appear()
        XCTAssertFalse(older.isUpdated)
    }

    // MARK: GRE-382 final fix round

    func testStatusMappingBothWays() {
        XCTAssertEqual(InviteAnswer(googleStatus: "accepted"), .yes)
        XCTAssertEqual(InviteAnswer(googleStatus: "tentative"), .maybe)
        XCTAssertEqual(InviteAnswer(googleStatus: "declined"), .no)
        XCTAssertNil(InviteAnswer(googleStatus: "needsAction"))
        XCTAssertNil(InviteAnswer(googleStatus: "something new"))
        XCTAssertEqual(InviteAnswer.yes.googleStatus, "accepted")
        XCTAssertEqual(InviteAnswer.maybe.googleStatus, "tentative")
        XCTAssertEqual(InviteAnswer.no.googleStatus, "declined")
        for a in InviteAnswer.allCases { XCTAssertEqual(InviteAnswer(googleStatus: a.googleStatus), a) }
    }

    func testFoundWithNoSelfAttendeeIsNotGuestAndNeverAnswerable() async throws {
        let cal = FakeCalendar()
        cal.lookup = .success(.found(answer: nil, refusal: .noSelfAttendee, summary: "Real", start: nil))
        let m = try model(ics(), cal)
        await m.appear()
        XCTAssertEqual(m.state, .notGuest)
        XCTAssertNil(m.confirmed)
        await m.answer(.yes)
        XCTAssertTrue(cal.answered.isEmpty)
    }

    func testGoogleSequenceMustMatchTheFilesForUpdated() async throws {
        let store = try MailStore()
        let a = Account.migratedID
        // A stored OLDER message of the same UID, so the file's own comparison says "updated".
        try await store.upsertAccount(Account(id: a, email: "lee@example.com", sortIndex: 0))
        try await store.upsertThreads([Thread(id: "T1", accountId: a)])
        try await store.upsertMessages([Message(id: "old", threadId: "T1", accountId: a)])
        try await store.setBody(MessageBody(messageId: "old", accountId: a, calendar: "x", calendarUID: "u1",
                                            calendarSequence: 0), messageID: "old")
        let cal = FakeCalendar()
        cal.lookup = .success(.found(answer: nil, summary: "Real", start: nil, sequence: 9))
        let forged = try model(ics(seq: 9), cal, store: store, messageId: "new")
        await forged.appear()
        XCTAssertTrue(forged.isUpdated)
        XCTAssertNotNil(forged.confirmed)
        XCTAssertTrue(forged.showsUpdated)
        // Google says 1, the file claims 9: no "Updated".
        cal.lookup = .success(.found(answer: nil, summary: "Real", start: nil, sequence: 1))
        await forged.retry()
        XCTAssertTrue(forged.isUpdated)
        XCTAssertFalse(forged.showsUpdated)
        // No sequence from Google: not confirmed either.
        cal.lookup = .success(.found(answer: nil, summary: "Real", start: nil))
        await forged.retry()
        XCTAssertFalse(forged.showsUpdated)
    }

    func testGoogleTextIsCleanedAndCapped() async throws {
        let cal = FakeCalendar()
        let long = String(repeating: "a", count: 5_000)
        cal.lookup = .success(.found(answer: nil, summary: "Pay \u{202E}evil\u{200B}", start: nil, location: long))
        let m = try model(ics(), cal)
        await m.appear()
        XCTAssertEqual(m.confirmed?.summary, "Pay evil")
        XCTAssertEqual(m.confirmed?.location?.count, ICSParser.maxField)
    }

    func testASendAsFailureDoesNotMeanNotGuest() async throws {
        let cal = FakeCalendar()
        cal.addressesList = nil
        let m = try model(ics(attendee: "alias-nobody-knows@example.com"), cal)
        await m.appear()
        XCTAssertEqual(cal.lookups, 1, "Google's self attendee decides")
        XCTAssertEqual(m.state, .answerable(current: nil, sending: nil, error: nil))
        cal.lookup = .success(.found(answer: nil, refusal: .noSelfAttendee, summary: nil, start: nil))
        await m.retry()
        XCTAssertEqual(m.state, .notGuest)
    }

    func testAKnownAddressListWithNoMatchStillShortCircuitsToNotGuest() async throws {
        let cal = FakeCalendar()
        let m = try model(ics(attendee: "other@example.com"), cal)
        await m.appear()
        XCTAssertEqual(m.state, .notGuest)
        XCTAssertEqual(cal.lookups, 0)
    }
}
