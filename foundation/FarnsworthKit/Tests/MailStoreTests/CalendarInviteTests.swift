import XCTest
@testable import MailStore

final class CalendarInviteTests: XCTestCase {
    private func ics(_ lines: [String]) -> String { lines.joined(separator: "\r\n") + "\r\n" }

    private let request = [
        "BEGIN:VCALENDAR", "PRODID:-//Google Inc//Google Calendar 70.9054//EN", "VERSION:2.0",
        "METHOD:REQUEST", "BEGIN:VEVENT",
        "DTSTART:20261106T180000Z", "DTEND:20261106T190000Z",
        "ORGANIZER;CN=Alex Kim:mailto:alex@example.com",
        "UID:abc123@google.com",
        "ATTENDEE;CUTYPE=INDIVIDUAL;ROLE=REQ-PARTICIPANT;PARTSTAT=NEEDS-ACTION;CN=Lee Wang;X-NUM-GUES",
        " TS=0:mailto:lee@example.com",
        "SEQUENCE:2", "SUMMARY:Design review", "LOCATION:Room 4\\, Floor 2",
        "END:VEVENT", "END:VCALENDAR",
    ]

    func testARequestParsesWithFoldedLinesAndEscapes() throws {
        let invite = try XCTUnwrap(ICSParser.parse(ics(request)))
        XCTAssertEqual(invite.method, .request)
        XCTAssertEqual(invite.uid, "abc123@google.com")
        XCTAssertEqual(invite.sequence, 2)
        XCTAssertEqual(invite.summary, "Design review")
        XCTAssertEqual(invite.location, "Room 4, Floor 2")
        XCTAssertEqual(invite.organizer, .init(name: "Alex Kim", email: "alex@example.com"))
        XCTAssertEqual(invite.start, .time(Date(timeIntervalSince1970: 1_793_988_000)))
        let me = try XCTUnwrap(invite.attendee(matching: ["LEE@example.com"]))
        XCTAssertEqual(me.partstat, "NEEDS-ACTION")
        XCTAssertEqual(me.name, "Lee Wang")
    }

    func testAnAllDayEventIsADateNotATime() throws {
        var lines = request
        lines[lines.firstIndex(of: "DTSTART:20261106T180000Z")!] = "DTSTART;VALUE=DATE:20261106"
        lines[lines.firstIndex(of: "DTEND:20261106T190000Z")!] = "DTEND;VALUE=DATE:20261107"
        let invite = try XCTUnwrap(ICSParser.parse(ics(lines)))
        XCTAssertEqual(invite.start, .date(year: 2026, month: 11, day: 6))
        XCTAssertEqual(invite.end, .date(year: 2026, month: 11, day: 7))
    }

    func testATZIDTimeIsReadInThatZone() throws {
        var lines = request
        lines[lines.firstIndex(of: "DTSTART:20261106T180000Z")!] = "DTSTART;TZID=America/New_York:20261106T130000"
        let invite = try XCTUnwrap(ICSParser.parse(ics(lines)))
        XCTAssertEqual(invite.start, .time(Date(timeIntervalSince1970: 1_793_988_000)))   // 18:00Z
    }

    /// Review focus 1: Outlook writes Windows zone names.
    func testAWindowsZoneNameIsMapped() throws {
        var lines = request
        lines[lines.firstIndex(of: "DTSTART:20261106T180000Z")!] = "DTSTART;TZID=Eastern Standard Time:20261106T130000"
        let invite = try XCTUnwrap(ICSParser.parse(ics(lines)))
        XCTAssertEqual(invite.start, .time(Date(timeIntervalSince1970: 1_793_988_000)))
    }

    func testACancelAndAReply() throws {
        var cancel = request; cancel[cancel.firstIndex(of: "METHOD:REQUEST")!] = "METHOD:CANCEL"
        XCTAssertEqual(ICSParser.parse(ics(cancel))?.method, .cancel)
        var reply = request; reply[reply.firstIndex(of: "METHOD:REQUEST")!] = "METHOD:REPLY"
        reply[reply.firstIndex(of: "ATTENDEE;CUTYPE=INDIVIDUAL;ROLE=REQ-PARTICIPANT;PARTSTAT=NEEDS-ACTION;CN=Lee Wang;X-NUM-GUES")!] =
            "ATTENDEE;PARTSTAT=ACCEPTED;CN=Lee Wang;X-NUM-GUES"
        let parsed = try XCTUnwrap(ICSParser.parse(ics(reply)))
        XCTAssertEqual(parsed.method, .reply)
        XCTAssertEqual(parsed.attendees.first?.partstat, "ACCEPTED")
    }

    /// Review focus 4: a series and an exception in one file. The exception is the one with RECURRENCE-ID.
    func testSeveralEventsPickTheOneWithARecurrenceIdThenTheFirst() throws {
        let series = Array(request[5..<14])   // the VEVENT's inner lines (DTSTART to LOCATION)
        var lines = Array(request[0..<4])
        lines += ["BEGIN:VEVENT"] + series + ["END:VEVENT"]
        lines += ["BEGIN:VEVENT", "RECURRENCE-ID:20261113T180000Z"] + series + ["END:VEVENT", "END:VCALENDAR"]
        let invite = try XCTUnwrap(ICSParser.parse(ics(lines)))
        XCTAssertEqual(invite.recurrenceId, "20261113T180000Z")
    }

    /// Review focus 5: caps and plain text.
    func testFieldsAreCappedAndControlCharactersRemoved() throws {
        var lines = request
        lines[lines.firstIndex(of: "SUMMARY:Design review")!] = "SUMMARY:" + String(repeating: "a", count: 50_000) + "\u{07}"
        let invite = try XCTUnwrap(ICSParser.parse(ics(lines)))
        XCTAssertEqual(invite.summary?.count, ICSParser.maxField)
        XCTAssertFalse(invite.summary!.contains("\u{07}"))
        XCTAssertNil(ICSParser.parse(String(repeating: "X", count: ICSParser.maxInput + 1)))
    }

    func testNotAnInvite() {
        XCTAssertNil(ICSParser.parse("hello"))
        XCTAssertNil(ICSParser.parse(ics(["BEGIN:VCALENDAR", "METHOD:PUBLISH", "BEGIN:VEVENT", "UID:x", "END:VEVENT", "END:VCALENDAR"])))
        XCTAssertNil(ICSParser.parse(ics(["BEGIN:VCALENDAR", "METHOD:REQUEST", "BEGIN:VEVENT", "END:VEVENT", "END:VCALENDAR"])),
                     "no UID")
    }

    // MARK: Fix round 1

    /// Item 1: a Windows zone name from CLDR's territory 001 table (Israel: UTC+2 in November).
    func testAWindowsZoneNameFromTheCLDRTableIsMapped() throws {
        var lines = request
        lines[lines.firstIndex(of: "DTSTART:20261106T180000Z")!] = "DTSTART;TZID=Israel Standard Time:20261106T200000"
        let invite = try XCTUnwrap(ICSParser.parse(ics(lines)))
        XCTAssertEqual(invite.start, .time(Date(timeIntervalSince1970: 1_793_988_000)))   // 20:00 IST = 18:00Z
    }

    /// Item 1: every mapping must name a zone this OS knows, so a typo cannot ship silently.
    func testEveryMappedWindowsZoneIsARealZone() {
        for (windowsName, ianaName) in ICSParser.windows {
            XCTAssertNotNil(TimeZone(identifier: ianaName), "\(windowsName) -> \(ianaName)")
        }
    }

    /// Item 1: the `tzone://Microsoft/` prefix Outlook writes is stripped. RFC 5545 requires a colon
    /// inside a parameter value to be quoted, so the test quotes it.
    func testATzoneMicrosoftPrefixIsStripped() throws {
        var lines = request
        lines[lines.firstIndex(of: "DTSTART:20261106T180000Z")!] =
            "DTSTART;TZID=\"tzone://Microsoft/Pacific Standard Time\":20261106T100000"
        let invite = try XCTUnwrap(ICSParser.parse(ics(lines)))
        XCTAssertEqual(invite.start, .time(Date(timeIntervalSince1970: 1_793_988_000)))   // 10:00 PST = 18:00Z
    }

    /// Item 1: an unknown zone gives no time, not the viewer's local time.
    func testAnUnknownZoneGivesNoStart() throws {
        var lines = request
        lines[lines.firstIndex(of: "DTSTART:20261106T180000Z")!] = "DTSTART;TZID=Not A Zone:20261106T130000"
        let invite = try XCTUnwrap(ICSParser.parse(ics(lines)))
        XCTAssertNil(invite.start)
        XCTAssertEqual(invite.end, .time(Date(timeIntervalSince1970: 1_793_991_600)))   // DTEND is still UTC
    }

    /// Item 1: a time with neither Z nor TZID is floating, read in the viewer's zone.
    func testAFloatingTimeIsReadInTheCurrentZone() throws {
        var lines = request
        lines[lines.firstIndex(of: "DTSTART:20261106T180000Z")!] = "DTSTART:20261106T130000"
        let invite = try XCTUnwrap(ICSParser.parse(ics(lines)))
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = .current; f.dateFormat = "yyyyMMdd'T'HHmmss"
        XCTAssertEqual(invite.start, .time(try XCTUnwrap(f.date(from: "20261106T130000"))))
    }

    /// Item 2: a VALARM before the event's SUMMARY must not supply the event's fields.
    func testANestedValarmIsNotReadAsTheEvent() throws {
        var lines = request
        let alarm = ["BEGIN:VALARM", "ACTION:EMAIL", "SUMMARY:Reminder", "ATTENDEE:mailto:x@y.com", "END:VALARM"]
        lines.insert(contentsOf: alarm, at: lines.firstIndex(of: "SEQUENCE:2")!)
        let invite = try XCTUnwrap(ICSParser.parse(ics(lines)))
        XCTAssertEqual(invite.summary, "Design review")
        XCTAssertEqual(invite.attendees.map(\.email), ["lee@example.com"])
    }

    /// Item 3: format characters (bidi overrides, zero-width spaces) and U+2028/U+2029 are removed.
    func testInvisibleAndBidiCharactersAreRemoved() throws {
        var lines = request
        lines[lines.firstIndex(of: "SUMMARY:Design review")!] = "SUMMARY:Design\u{202E}review\u{200B}!\u{2028}x\u{FEFF}"
        let invite = try XCTUnwrap(ICSParser.parse(ics(lines)))
        XCTAssertEqual(invite.summary, "Designreview!x")
    }

    /// Missing case: with no RECURRENCE-ID anywhere, the first event wins.
    func testWithNoRecurrenceIdTheFirstEventIsPicked() throws {
        let lines = Array(request[0..<4]) + [
            "BEGIN:VEVENT", "UID:first@x", "END:VEVENT",
            "BEGIN:VEVENT", "UID:second@x", "END:VEVENT", "END:VCALENDAR",
        ]
        let invite = try XCTUnwrap(ICSParser.parse(ics(lines)))
        XCTAssertEqual(invite.uid, "first@x")
    }
}
