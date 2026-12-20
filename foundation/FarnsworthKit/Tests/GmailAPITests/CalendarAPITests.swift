import XCTest
@testable import GmailAPI

final class CalendarAPITests: XCTestCase {
    func testEventsParseWithSelfAttendee() throws {
        let json = """
        {"items":[{"id":"e1","status":"confirmed","htmlLink":"https://www.google.com/calendar/event?eid=x",
          "attendees":[{"email":"alex@example.com","organizer":true,"responseStatus":"accepted"},
                       {"email":"lee@example.com","self":true,"responseStatus":"needsAction"}]}]}
        """
        let events = try LiveCalendarAPI.parseEvents(Data(json.utf8))
        XCTAssertEqual(events.first?.id, "e1")
        XCTAssertEqual(events.first?.attendees.first { $0.isSelf }?.responseStatus, "needsAction")
    }

    func testAnEventWithNoAttendeesParses() throws {
        XCTAssertEqual(try LiveCalendarAPI.parseEvents(Data(#"{"items":[{"id":"e2"}]}"#.utf8)).first?.attendees, [])
        XCTAssertEqual(try LiveCalendarAPI.parseEvents(Data(#"{}"#.utf8)), [])
    }

    func testTheRespondRequestSendsOnlyTheUsersOwnAnswer() throws {
        let r = LiveCalendarAPI.respondRequest(eventId: "e/1", email: "lee+x@example.com", answer: .tentative, sendUpdates: "all")
        XCTAssertEqual(r.httpMethod, "PATCH")
        XCTAssertEqual(r.url?.absoluteString,
                       "https://www.googleapis.com/calendar/v3/calendars/primary/events/e%2F1?sendUpdates=all")
        let body = try JSONSerialization.jsonObject(with: r.httpBody!) as! [String: Any]
        XCTAssertEqual(body["attendeesOmitted"] as? Bool, true)
        let attendees = body["attendees"] as! [[String: String]]
        XCTAssertEqual(attendees, [["email": "lee+x@example.com", "responseStatus": "tentative"]])
    }

    func testRecurrenceIdBecomesRFC3339() {
        XCTAssertEqual(LiveCalendarAPI.rfc3339("20261113T180000Z"), "2026-11-13T18:00:00Z")
        XCTAssertEqual(LiveCalendarAPI.rfc3339("20261113"), "2026-11-13")
        XCTAssertNil(LiveCalendarAPI.rfc3339("garbage"))
    }

    func testTheFindRequestEncodesAUIDWithAtAndPlus() {
        let url = LiveCalendarAPI.findURL(iCalUID: "a+b@google.com")
        XCTAssertEqual(url.absoluteString,
                       "https://www.googleapis.com/calendar/v3/calendars/primary/events?iCalUID=a%2Bb%40google.com&showDeleted=true&maxResults=250")
    }

    private func items(_ json: String) throws -> [LiveCalendarAPI.WireEvent] {
        try LiveCalendarAPI.parseWire(Data(json.utf8))
    }

    func testWithoutARecurrenceIdThePickIsTheSeriesItemElseTheFirst() throws {
        let list = try items(#"{"items":[{"id":"i1","recurringEventId":"s"},{"id":"s"}]}"#)
        XCTAssertEqual(LiveCalendarAPI.pick(list, recurrenceId: nil), .event(try LiveCalendarAPI.parseEvents(Data(#"{"items":[{"id":"s"}]}"#.utf8))[0]))
        let only = try items(#"{"items":[{"id":"i1","recurringEventId":"s"},{"id":"i2","recurringEventId":"s"}]}"#)
        guard case .event(let e) = LiveCalendarAPI.pick(only, recurrenceId: nil) else { return XCTFail() }
        XCTAssertEqual(e.id, "i1")
        XCTAssertEqual(LiveCalendarAPI.pick([], recurrenceId: nil), .none)
    }

    func testARecurrenceIdMatchingAnInstanceNeedsNoSecondCall() throws {
        let list = try items("""
        {"items":[{"id":"s"},{"id":"i1","recurringEventId":"s","originalStartTime":{"dateTime":"2026-11-13T10:00:00-08:00"}}]}
        """)
        guard case .event(let e) = LiveCalendarAPI.pick(list, recurrenceId: "20261113T180000Z") else { return XCTFail() }
        XCTAssertEqual(e.id, "i1")
    }

    func testARecurrenceIdWithNoMatchAsksTheSeriesForInstances() throws {
        let list = try items(#"{"items":[{"id":"s"}]}"#)
        XCTAssertEqual(LiveCalendarAPI.pick(list, recurrenceId: "20261113T180000Z"), .needsInstances(seriesId: "s"))
    }

    func testADateOnlyRecurrenceIdMatchesAnAllDayInstance() throws {
        let list = try items(#"{"items":[{"id":"i1","recurringEventId":"s","originalStartTime":{"date":"2026-11-13"}}]}"#)
        guard case .event(let e) = LiveCalendarAPI.pick(list, recurrenceId: "20261113") else { return XCTFail() }
        XCTAssertEqual(e.id, "i1")
    }

    func testTheInstancesURL() {
        XCTAssertEqual(LiveCalendarAPI.instancesURL(seriesId: "s/1", originalStart: "2026-11-13T18:00:00Z").absoluteString,
                       "https://www.googleapis.com/calendar/v3/calendars/primary/events/s%2F1/instances?originalStart=2026-11-13T18%3A00%3A00Z&showDeleted=true")
    }

    func testEndAndLocationParse() throws {
        let data = Data(#"""
        {"items":[{"id":"t","start":{"dateTime":"2026-11-13T10:00:00-08:00"},"end":{"dateTime":"2026-11-13T11:30:00-08:00"},"location":"Room 4"},
         {"id":"d","start":{"date":"2026-11-06"},"end":{"date":"2026-11-09"}},{"id":"n"}]}
        """#.utf8)
        let e = try LiveCalendarAPI.parseEvents(data)
        XCTAssertEqual(e[0].end, "2026-11-13T11:30:00-08:00"); XCTAssertEqual(e[0].location, "Room 4")
        XCTAssertEqual(e[1].end, "2026-11-09"); XCTAssertNil(e[1].location)
        XCTAssertNil(e[2].end); XCTAssertNil(e[2].location)
    }

    func testOrganizerSummaryAndStartParse() throws {
        let json = """
        {"items":[{"id":"e1","summary":"Standup","organizer":{"email":"alex@example.com"},
          "start":{"dateTime":"2026-11-13T10:00:00-08:00"}},
         {"id":"e2","start":{"date":"2026-11-14"}},{"id":"e3"}]}
        """
        let e = try LiveCalendarAPI.parseEvents(Data(json.utf8))
        XCTAssertEqual(e[0].organizerEmail, "alex@example.com")
        XCTAssertEqual(e[0].summary, "Standup")
        XCTAssertEqual(e[0].start, "2026-11-13T10:00:00-08:00")
        XCTAssertEqual(e[1].start, "2026-11-14")
        XCTAssertNil(e[1].organizerEmail)
        XCTAssertNil(e[2].summary); XCTAssertNil(e[2].start); XCTAssertNil(e[2].organizerEmail)
        let one = try LiveCalendarAPI.parseEvent(Data(#"{"id":"x","summary":"S","organizer":{"email":"o@x.com"},"start":{"date":"2026-01-01"}}"#.utf8))
        XCTAssertEqual(one.organizerEmail, "o@x.com"); XCTAssertEqual(one.summary, "S"); XCTAssertEqual(one.start, "2026-01-01")
    }

    func testANonASCIIUIDIsPercentEncoded() {
        let url = LiveCalendarAPI.findURL(iCalUID: "ü@x")
        XCTAssertTrue(url.absoluteString.contains("iCalUID=%C3%BC%40x&"), url.absoluteString)
    }

    func testTheSessionKeepsNoCache() {
        XCTAssertNil(LiveCalendarAPI.sessionConfiguration.urlCache)
    }

    // MARK: self attendee and organizer match (GRE-382 task 7)

    private func event(organizer: String?, _ attendees: [CalendarEvent.Attendee]) -> CalendarEvent {
        CalendarEvent(id: "e", status: nil, attendees: attendees, htmlLink: nil, organizerEmail: organizer)
    }

    func testOrganizerThatDiffersDoesNotMatch() {
        XCTAssertFalse(event(organizer: "evil@x.com", []).organizerMatches("alex@example.com"))
    }

    func testOrganizerMatchIgnoresCaseAndWhitespace() {
        XCTAssertTrue(event(organizer: " Alex@Example.com ", []).organizerMatches("alex@example.COM\n"))
    }

    func testOrganizerMatchFailsWhenEitherSideIsNil() {
        XCTAssertFalse(event(organizer: nil, []).organizerMatches("alex@example.com"))
        XCTAssertFalse(event(organizer: "alex@example.com", []).organizerMatches(nil))
        XCTAssertFalse(event(organizer: nil, []).organizerMatches(nil))
    }

    func testSelfAttendeeIsPickedOverAnotherOnTheSameDomain() {
        let other = CalendarEvent.Attendee(email: "bob@example.com", isSelf: false, responseStatus: "accepted")
        let mine = CalendarEvent.Attendee(email: "lee@example.com", isSelf: true, responseStatus: "needsAction")
        XCTAssertEqual(event(organizer: nil, [other, mine]).selfAttendee, mine)
    }

    func testNoSelfAttendeeIsNil() {
        let other = CalendarEvent.Attendee(email: "lee@example.com", isSelf: false, responseStatus: "accepted")
        XCTAssertNil(event(organizer: nil, [other]).selfAttendee)
    }

    // MARK: one predicate for read and write (GRE-382 final fix)

    private func full(status: String? = "confirmed", organizer: String? = "org@example.com",
                      selfAttendee: Bool = true) -> CalendarEvent {
        CalendarEvent(id: "e", status: status,
                      attendees: [.init(email: "lee@example.com", isSelf: selfAttendee, responseStatus: "needsAction")],
                      htmlLink: nil, organizerEmail: organizer)
    }

    func testAnswerableWhenOrganizerMatchesAndSelfAttendeeAndNotCancelled() {
        XCTAssertNil(full().answerRefusal(forOrganizer: " ORG@example.com"))
    }

    func testRefusalReasons() {
        XCTAssertEqual(full(organizer: "evil@x.com").answerRefusal(forOrganizer: "org@example.com"), .organizerMismatch)
        XCTAssertEqual(full(organizer: nil).answerRefusal(forOrganizer: "org@example.com"), .organizerMismatch)
        XCTAssertEqual(full().answerRefusal(forOrganizer: nil), .organizerMismatch)
        XCTAssertEqual(full(status: "cancelled").answerRefusal(forOrganizer: "org@example.com"), .cancelled)
        XCTAssertEqual(full(selfAttendee: false).answerRefusal(forOrganizer: "org@example.com"), .noSelfAttendee)
    }

    func testRefusalOrderIsMismatchThenCancelledThenNoSelf() {
        XCTAssertEqual(full(status: "cancelled", organizer: "evil@x.com", selfAttendee: false)
            .answerRefusal(forOrganizer: "org@example.com"), .organizerMismatch)
        XCTAssertEqual(full(status: "cancelled", selfAttendee: false)
            .answerRefusal(forOrganizer: "org@example.com"), .cancelled)
    }

    func testSequenceParses() throws {
        let e = try LiveCalendarAPI.parseEvents(Data(#"{"items":[{"id":"a","sequence":3},{"id":"b"}]}"#.utf8))
        XCTAssertEqual(e[0].sequence, 3)
        XCTAssertNil(e[1].sequence)
    }

    /// The redesigned banner (founder, 2026-11-06) shows Google's guests, Meet link and repeat rule.
    func testGuestsMeetLinkAndRecurrenceParse() throws {
        let json = #"""
        {"id":"s","hangoutLink":"https://meet.google.com/abc-defg-hij",
         "recurrence":["RRULE:FREQ=WEEKLY;COUNT=4;BYDAY=MO"],
         "attendees":[{"email":"o@x.com","organizer":true,"responseStatus":"accepted","displayName":"Org"},
                      {"email":"me@x.com","self":true}]}
        """#
        let e = try LiveCalendarAPI.parseEvent(Data(json.utf8))
        XCTAssertEqual(e.meetLink, "https://meet.google.com/abc-defg-hij")
        XCTAssertEqual(e.recurrence, ["RRULE:FREQ=WEEKLY;COUNT=4;BYDAY=MO"])
        XCTAssertFalse(e.isOccurrence)
        XCTAssertEqual(e.attendees.first?.name, "Org")
        XCTAssertEqual(e.attendees.first?.isOrganizer, true)
        XCTAssertEqual(e.attendees.last?.isOrganizer, false)
        XCTAssertNil(e.attendees.last?.name)
        let one = try LiveCalendarAPI.parseEvent(Data(#"{"id":"s_1","recurringEventId":"s"}"#.utf8))
        XCTAssertTrue(one.isOccurrence)
        XCTAssertEqual(one.recurrence, [])
        XCTAssertNil(one.meetLink)
    }

    func testStatusMappingBothWays() {
        XCTAssertEqual(CalendarAnswer.accepted.rawValue, "accepted")
        XCTAssertEqual(CalendarAnswer.tentative.rawValue, "tentative")
        XCTAssertEqual(CalendarAnswer.declined.rawValue, "declined")
        XCTAssertEqual(CalendarAnswer(rawValue: "tentative"), .tentative)
        XCTAssertNil(CalendarAnswer(rawValue: "needsAction"))
    }

    // MARK: the write path refuses with a distinct error

    private final class FakeClient: CalendarAPIClient, @unchecked Sendable {
        var event: CalendarEvent?
        var responded: [(String, String, CalendarAnswer)] = []
        func event(iCalUID: String, recurrenceId: String?) async throws -> CalendarEvent? { event }
        func respond(eventId: String, email: String, answer: CalendarAnswer, sendUpdates: String) async throws -> CalendarEvent {
            responded.append((eventId, email, answer))
            return event!
        }
    }

    private func attempt(_ client: FakeClient) async -> CalendarAnswerRefused.Reason? {
        do {
            try await client.answerInvitation(iCalUID: "u", recurrenceId: nil, organizer: "org@example.com",
                                              answer: .declined, sendUpdates: "all")
            return nil
        } catch let r as CalendarAnswerRefused {
            return r.reason
        } catch {
            XCTFail("unexpected \(error)"); return nil
        }
    }

    func testTheWriteRefusesWithAReasonAndWritesNothing() async {
        let c = FakeClient()
        let none = await attempt(c)
        XCTAssertEqual(none, .eventNotFound)
        c.event = full(organizer: "evil@x.com")
        let mismatch = await attempt(c)
        XCTAssertEqual(mismatch, .organizerMismatch)
        c.event = full(status: "cancelled")
        let cancelled = await attempt(c)
        XCTAssertEqual(cancelled, .cancelled)
        c.event = full(selfAttendee: false)
        let noSelf = await attempt(c)
        XCTAssertEqual(noSelf, .noSelfAttendee)
        XCTAssertTrue(c.responded.isEmpty)
    }

    func testTheWriteAnswersAsTheSelfAttendee() async {
        let c = FakeClient()
        c.event = full()
        let refused = await attempt(c)
        XCTAssertNil(refused)
        XCTAssertEqual(c.responded.count, 1)
        XCTAssertEqual(c.responded.first?.1, "lee@example.com")
        XCTAssertEqual(c.responded.first?.2, .declined)
    }

    // MARK: respond is never retried (it mails the organizer)

    private final class Stub: URLProtocol {
        nonisolated(unsafe) static var requests: [(method: String, status: Int)] = []
        nonisolated(unsafe) static var status = 503
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() {
            Stub.requests.append((request.httpMethod ?? "GET", Stub.status))
            let resp = HTTPURLResponse(url: request.url!, statusCode: Stub.status, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data("{}".utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
        override func stopLoading() {}
    }

    private struct Token: GmailTokenProvider { func accessToken() async throws -> String { "t" } }

    func testA503OnRespondMakesExactlyOneRequest() async {
        Stub.requests = []; Stub.status = 503
        let config = LiveCalendarAPI.sessionConfiguration.copy() as! URLSessionConfiguration
        config.protocolClasses = [Stub.self]
        let api = LiveCalendarAPI(tokenProvider: Token(), session: URLSession(configuration: config))
        do {
            _ = try await api.respond(eventId: "e", email: "a@b.com", answer: .accepted, sendUpdates: "all")
            XCTFail("should throw")
        } catch CalendarError.http(let status, _) {
            XCTAssertEqual(status, 503)
        } catch { XCTFail("\(error)") }
        XCTAssertEqual(Stub.requests.count, 1)
        XCTAssertEqual(Stub.requests.first?.method, "PATCH")
    }
}
