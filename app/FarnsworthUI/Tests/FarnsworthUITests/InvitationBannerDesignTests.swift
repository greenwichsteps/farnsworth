import XCTest
import SwiftUI
import MailStore
@testable import FarnsworthUI

/// GRE-382 redesign (founder, 2026-11-06): the repeat line, the Join button's URL rule, the guest list and
/// the date tile.
@MainActor
final class InvitationBannerDesignTests: XCTestCase {
    func testRecurrenceLines() {
        let d = { (r: [String]) in RecurrenceText.describe(r, isOccurrence: false) }
        XCTAssertEqual(d(["RRULE:FREQ=WEEKLY;WKST=SU;COUNT=4;BYDAY=MO"]), "Weekly on Monday, 4 times")
        XCTAssertEqual(d(["RRULE:FREQ=DAILY;COUNT=3"]), "Daily, 3 times")
        XCTAssertEqual(d(["RRULE:FREQ=WEEKLY;INTERVAL=2;BYDAY=MO,WE"]), "Every 2 weeks on Monday and Wednesday")
        XCTAssertEqual(d(["RRULE:FREQ=MONTHLY;UNTIL=20261231T075959Z"]), "Monthly, until Dec 31, 2026")
        XCTAssertEqual(d(["EXDATE:20261123", "RRULE:FREQ=YEARLY;COUNT=1"]), "Yearly, once")
        XCTAssertEqual(d(["RRULE:FREQ=MONTHLY;BYDAY=1MO"]), "Monthly")
        XCTAssertEqual(d(["RRULE:FREQ=HOURLY"]), "Repeats", "an unknown shape is never a wrong sentence")
        XCTAssertEqual(d(["RRULE:FREQ=WEEKLY;INTERVAL=0"]), "Repeats")
        XCTAssertEqual(d(["RDATE:20261201"]), "Repeats")
        XCTAssertNil(d([]))
        XCTAssertEqual(RecurrenceText.describe(["RRULE:FREQ=WEEKLY;COUNT=4"], isOccurrence: false, startWeekday: 2),
                       "Weekly on Monday, 4 times", "Google's own shape: the start names the day")
        XCTAssertEqual(d(["RRULE:FREQ=WEEKLY;COUNT=4"]), "Weekly, 4 times")
        XCTAssertEqual(RecurrenceText.describe(["RRULE:FREQ=DAILY"], isOccurrence: false, startWeekday: 2), "Daily")
        let la = TimeZone(identifier: "America/Los_Angeles")!
        XCTAssertEqual(InvitationBanner.weekday(ofGoogleStart: "2026-11-16T10:00:00-08:00", zone: la), 2)
        XCTAssertEqual(InvitationBanner.weekday(ofGoogleStart: "2026-11-18", zone: la), 4)
        XCTAssertNil(InvitationBanner.weekday(ofGoogleStart: nil))
        XCTAssertEqual(RecurrenceText.describe([], isOccurrence: true), "One occurrence of a repeating event")
    }

    func testOnlyAnHTTPSMeetAddressBecomesTheJoinButton() {
        XCTAssertEqual(InvitationBannerModel.meetURL("https://meet.google.com/abc-defg-hij")?.absoluteString,
                       "https://meet.google.com/abc-defg-hij")
        for bad in ["http://meet.google.com/abc", "https://meet.google.com.evil.com/abc", "https://evil.com/meet.google.com",
                    "https://user@meet.google.com/abc", "https://meet.google.com:8443/abc", "javascript:alert(1)",
                    "file:///etc/passwd", "", "meet.google.com/abc"] {
            XCTAssertNil(InvitationBannerModel.meetURL(bad), bad)
        }
        XCTAssertNil(InvitationBannerModel.meetURL(nil))
    }

    func testTheModelCarriesGoogleGuestsMeetAndRepeatsCleaned() async throws {
        let ics = "BEGIN:VCALENDAR\r\nMETHOD:REQUEST\r\nBEGIN:VEVENT\r\nUID:u1\r\nORGANIZER:mailto:org@example.com\r\n"
            + "ATTENDEE:mailto:lee@example.com\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n"
        let cal = FakeCalendar()
        cal.lookup = .success(.found(answer: nil, summary: "S", start: nil,
                                     guests: [InviteGuest(email: "org@example.com", name: "Org\u{202E}evil", isOrganizer: true)],
                                     meetLink: "https://evil.com/x", recurrence: ["RRULE:FREQ=DAILY;COUNT=2"]))
        let m = InvitationBannerModel(invite: ICSParser.parse(ics)!, accountId: Account.migratedID, messageId: "m1",
                                      store: try MailStore(), calendar: cal)
        await m.appear()
        XCTAssertEqual(m.confirmed?.guests.first?.name, "Orgevil", "Google's names get the file's cleaning")
        XCTAssertNil(m.confirmed?.meetLink, "a non-Meet address draws no Join button")
        XCTAssertEqual(m.confirmed?.repeats, "Daily, 2 times")
    }

    func testYourRowFollowsYourAnswer() async throws {
        // Live 2026-11-06: Yes was sent and Google said accepted, but "You" kept its empty circle: the row
        // read Google's answer from the lookup, the buttons read the model's. The row must follow the buttons.
        let ics = "BEGIN:VCALENDAR\r\nMETHOD:REQUEST\r\nBEGIN:VEVENT\r\nUID:u1\r\nORGANIZER:mailto:org@example.com\r\n"
            + "ATTENDEE:mailto:lee@example.com\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n"
        let cal = FakeCalendar()
        cal.lookup = .success(.found(answer: nil, summary: "S", start: nil,
                                     guests: [InviteGuest(email: "org@example.com", answer: .yes, isOrganizer: true),
                                              InviteGuest(email: "lee@example.com", isYou: true)]))
        let m = InvitationBannerModel(invite: ICSParser.parse(ics)!, accountId: Account.migratedID, messageId: "m1",
                                      store: try MailStore(), calendar: cal)
        await m.appear()
        XCTAssertEqual(m.guests.map(\.answer), [.yes, nil])
        await m.answer(.maybe)
        XCTAssertEqual(m.guests.map(\.answer), [.yes, .maybe], "only your row changes")
        cal.answerResult = .failure(URLError(.badServerResponse))
        await m.answer(.no)
        XCTAssertEqual(m.guests.last?.answer, .maybe, "a refused answer leaves your row as it was")
    }

    func testGuestOrderAndLabels() {
        let g = [InviteGuest(email: "b@x.com"), InviteGuest(email: "me@x.com", name: "Me", isYou: true),
                 InviteGuest(email: "o@x.com", name: "  ", isOrganizer: true), InviteGuest(email: "a@x.com", name: "Ann")]
        XCTAssertEqual(GuestList.ordered(g).map(\.email), ["o@x.com", "me@x.com", "b@x.com", "a@x.com"])
        XCTAssertEqual(GuestList.ordered(g).map(GuestList.label), ["o@x.com", "You", "b@x.com", "Ann"])
    }

    func testTheTileFollowsGooglesStartInTheUsersZone() {
        let ics = "BEGIN:VCALENDAR\r\nMETHOD:REQUEST\r\nBEGIN:VEVENT\r\nUID:u1\r\nDTSTART:20261201T060000Z\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n"
        let i = ICSParser.parse(ics)!
        let la = TimeZone(identifier: "America/Los_Angeles")!, us = Locale(identifier: "en_US")
        let file = InvitationBanner.tileText(invite: i, confirmed: nil, zone: la, locale: us)
        XCTAssertEqual(file?.month, "NOV"); XCTAssertEqual(file?.day, "30")
        let google = InvitationBanner.tileText(invite: i, confirmed: .init(summary: nil, start: "2026-11-18"), zone: la, locale: us)
        XCTAssertEqual(google?.month, "NOV"); XCTAssertEqual(google?.day, "18", "an all-day date is not shifted by the zone")
        XCTAssertNil(InvitationBanner.tileText(invite: i, confirmed: .init(summary: nil, start: nil), zone: la, locale: us),
                     "confirmed with no start: no tile, never the file's date")
    }
}
