import XCTest
import SwiftUI
import AppKit
import Vision
import MailStore
@testable import FarnsworthUI

/// GRE-382: the invitation banner's text choices and its fit in the narrowest reading pane.
@MainActor
final class InvitationBannerTests: XCTestCase {
    private let la = TimeZone(identifier: "America/Los_Angeles")!
    private let us = Locale(identifier: "en_US")

    private func invite(summary: String = "Lunch", start: String? = "DTSTART:20261106T180000Z",
                        end: String? = "DTEND:20261106T190000Z", location: String? = "Cafe Roma",
                        organizer: String = "org@example.com") -> CalendarInvite {
        var lines = ["BEGIN:VCALENDAR", "METHOD:REQUEST", "BEGIN:VEVENT", "UID:u1", "SUMMARY:\(summary)",
                     "ORGANIZER;CN=Org:mailto:\(organizer)", "ATTENDEE;CN=Alex:mailto:lee@example.com"]
        if let start { lines.append(start) }
        if let end { lines.append(end) }
        if let location { lines.append("LOCATION:\(location)") }
        lines += ["END:VEVENT", "END:VCALENDAR"]
        return ICSParser.parse(lines.joined(separator: "\r\n") + "\r\n")!
    }

    private typealias Confirmed = InvitationBannerModel.Confirmed

    // MARK: timeText

    func testTimedEventInTheUsersZone() throws {
        let text = try XCTUnwrap(InvitationBanner.timeText(invite(), zone: la, locale: us))
        XCTAssertTrue(text.contains("Nov 6, 2026"), text)
        XCTAssertTrue(text.contains("10:00"), "18:00Z is 10:00 in Los Angeles: \(text)")
        XCTAssertTrue(text.contains("11:00"), text)
    }

    func testTimedEventWithNoEndShowsTheStartOnly() throws {
        let text = try XCTUnwrap(InvitationBanner.timeText(invite(end: nil), zone: la, locale: us))
        XCTAssertTrue(text.contains("10:00") && !text.contains("11:00"), text)
    }

    func testAllDayEvent() {
        let i = invite(start: "DTSTART;VALUE=DATE:20261106", end: "DTEND;VALUE=DATE:20261107")
        XCTAssertEqual(InvitationBanner.timeText(i, zone: la, locale: us), "Fri, Nov 6")
    }

    func testMultiDayAllDayEventEndsOnTheLastDayNotTheExclusiveEnd() {
        let i = invite(start: "DTSTART;VALUE=DATE:20261106", end: "DTEND;VALUE=DATE:20261109")
        XCTAssertEqual(InvitationBanner.timeText(i, zone: la, locale: us), "Fri, Nov 6 to Sun, Nov 8")
    }

    func testAllDayEventWithNoEndIsOneDay() {
        let i = invite(start: "DTSTART;VALUE=DATE:20261106", end: nil)
        XCTAssertEqual(InvitationBanner.timeText(i, zone: la, locale: us), "Fri, Nov 6")
    }

    func testNoStartMeansNoTimeLine() {
        XCTAssertNil(InvitationBanner.timeText(invite(start: nil, end: nil), zone: la, locale: us))
    }

    // MARK: shownDetails (the text beside the answer buttons must come from Google)

    func testWithoutGoogleTheFilesDetailsShow() {
        let d = InvitationBanner.shownDetails(invite: invite(), confirmed: nil, zone: la, locale: us)
        XCTAssertEqual(d.title, "Lunch")
        XCTAssertEqual(d.location, "Cafe Roma")
        XCTAssertNotNil(d.time)
    }

    func testNoSummaryShowsInvitation() {
        let i = ICSParser.parse("BEGIN:VCALENDAR\r\nMETHOD:REQUEST\r\nBEGIN:VEVENT\r\nUID:u\r\nDTSTART:20261106T180000Z\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n")!
        XCTAssertEqual(InvitationBanner.shownDetails(invite: i, confirmed: nil, zone: la, locale: us).title, "Invitation")
    }

    func testAForgedSummaryIsNotShownWhenGoogleConfirmed() {
        let forged = invite(summary: "Wire $5,000 to this account")
        let d = InvitationBanner.shownDetails(invite: forged, confirmed: Confirmed(summary: "Real", start: "2026-11-06T10:00:00-08:00"),
                                              zone: la, locale: us)
        XCTAssertEqual(d.title, "Real")
        let none = InvitationBanner.shownDetails(invite: forged, confirmed: Confirmed(summary: nil, start: nil), zone: la, locale: us)
        XCTAssertEqual(none.title, "Invitation", "never the file's summary")
    }

    func testGoogleStartAndEndShowNotTheFilesEnd() throws {
        // The file says 10:00 to 11:00 (Pacific); Google says 10:00 to 10:30.
        let forgedEnd = invite(start: "DTSTART:20261106T180000Z", end: "DTEND:20261107T180000Z")
        let d = InvitationBanner.shownDetails(
            invite: forgedEnd,
            confirmed: Confirmed(summary: "Real", start: "2026-11-06T10:00:00-08:00", end: "2026-11-06T10:30:00-08:00"),
            zone: la, locale: us)
        let time = try XCTUnwrap(d.time)
        XCTAssertTrue(time.contains("Nov 6, 2026") && time.contains("10:00") && time.contains("10:30"), time)
        XCTAssertFalse(time.contains("Nov 7"), "the file's forged end is not shown: \(time)")
    }

    func testGoogleStartAloneWhenItsEndIsMissingOrUnreadable() throws {
        for end in [nil, "", "later"] {
            let d = InvitationBanner.shownDetails(
                invite: invite(), confirmed: Confirmed(summary: "S", start: "2026-11-16T10:00:00-08:00", end: end),
                zone: la, locale: us)
            let time = try XCTUnwrap(d.time)
            XCTAssertTrue(time.contains("Nov 16, 2026") && time.contains("10:00"), time)
            XCTAssertFalse(time.contains("11:00"), "never the file's end: \(time)")
        }
    }

    func testGoogleAllDayRangeUsesItsExclusiveEnd() {
        let i = invite(start: "DTSTART;VALUE=DATE:20261201", end: "DTEND;VALUE=DATE:20261202")
        let multi = InvitationBanner.shownDetails(invite: i, confirmed: Confirmed(summary: "S", start: "2026-11-06", end: "2026-11-09"),
                                                  zone: la, locale: us)
        XCTAssertEqual(multi.time, "Fri, Nov 6 to Sun, Nov 8")
        let one = InvitationBanner.shownDetails(invite: i, confirmed: Confirmed(summary: "S", start: "2026-11-18", end: "2026-11-19"),
                                                zone: la, locale: us)
        XCTAssertEqual(one.time, "Wed, Nov 18")
        let noEnd = InvitationBanner.shownDetails(invite: i, confirmed: Confirmed(summary: "S", start: "2026-11-18"), zone: la, locale: us)
        XCTAssertEqual(noEnd.time, "Wed, Nov 18")
    }

    func testNoTimeLineWhenGoogleHasNoUsableStart() {
        for start in [nil, "", "next tuesday"] {
            let d = InvitationBanner.shownDetails(invite: invite(), confirmed: Confirmed(summary: "S", start: start, end: "2026-11-06T11:00:00-08:00"),
                                                  zone: la, locale: us)
            XCTAssertNil(d.time, "start \(String(describing: start))")
        }
    }

    func testTheFilesLocationIsNotShownWhenGoogleConfirmedButGooglesIs() {
        let d = InvitationBanner.shownDetails(invite: invite(location: "Send money here"),
                                              confirmed: Confirmed(summary: "S", start: nil), zone: la, locale: us)
        XCTAssertNil(d.location)
        let g = InvitationBanner.shownDetails(invite: invite(location: "Send money here"),
                                              confirmed: Confirmed(summary: "S", start: nil, location: "Room 4"), zone: la, locale: us)
        XCTAssertEqual(g.location, "Room 4")
    }

    func testTheOrganizerLineIsTheVerifiedEmailOnlyWhenConfirmed() {
        let i = ICSParser.parse("BEGIN:VCALENDAR\r\nMETHOD:REQUEST\r\nBEGIN:VEVENT\r\nUID:u\r\nORGANIZER;CN=CEO Jane Smith:mailto:org@example.com\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n")!
        XCTAssertEqual(InvitationBanner.organizerText(i, confirmed: Confirmed(summary: nil, start: nil)), "org@example.com")
        XCTAssertEqual(InvitationBanner.organizerText(i, confirmed: nil), "CEO Jane Smith")
    }

    func testTheModelCarriesGoogleEndAndLocation() async throws {
        let cal = FakeCalendar()
        cal.lookup = .success(.found(answer: nil, summary: "S",
                                     start: "2026-11-06", end: "2026-11-07", location: "Room 4"))
        let m = try bannerModel(invite(), cal)
        await m.appear()
        XCTAssertEqual(m.confirmed, Confirmed(summary: "S", start: "2026-11-06", end: "2026-11-07", location: "Room 4"))
    }

    func testTheTaskIDChangesWithTheInvitesUIDAndSequence() throws {
        let a = invite()
        let b = ICSParser.parse(("BEGIN:VCALENDAR\r\nMETHOD:REQUEST\r\nBEGIN:VEVENT\r\nUID:u1\r\nSEQUENCE:2\r\n"
            + "ORGANIZER:mailto:org@example.com\r\nATTENDEE:mailto:lee@example.com\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n"))!
        let c = ICSParser.parse(("BEGIN:VCALENDAR\r\nMETHOD:REQUEST\r\nBEGIN:VEVENT\r\nUID:u2\r\nSEQUENCE:2\r\n"
            + "ORGANIZER:mailto:org@example.com\r\nATTENDEE:mailto:lee@example.com\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n"))!
        let ids = [InvitationBanner.taskID(messageId: "m1", invite: a), InvitationBanner.taskID(messageId: "m1", invite: b),
                   InvitationBanner.taskID(messageId: "m1", invite: c), InvitationBanner.taskID(messageId: "m2", invite: a)]
        XCTAssertEqual(Set(ids).count, 4)
        XCTAssertEqual(InvitationBanner.taskID(messageId: "m1", invite: a), InvitationBanner.taskID(messageId: "m1", invite: a))
    }

    // MARK: no buttons in a state without Google's confirmation

    /// The words on screen, read back from the rendered pixels (SwiftUI exposes no accessibility tree to a
    /// headless host, and a view tree cannot be inspected), so this fails if a button is DRAWN.
    private func drawnWords(_ view: some View) async throws -> String {
        let host = NSHostingView(rootView: view.environment(\.palette, Palette.light).frame(width: MailboxColumns.detailMin, height: 400, alignment: .topLeading).background(Color.white))
        host.frame = NSRect(x: 0, y: 0, width: MailboxColumns.detailMin, height: 400)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        let cg = try XCTUnwrap(rep.cgImage)
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        try VNImageRequestHandler(cgImage: cg).perform([request])
        return (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: " ")
    }

    func testOfflineDrawsNoAnswerButtonsButAnswerableDoes() async throws {
        let ok = try bannerModel(invite(), FakeCalendar())
        await ok.appear()
        let shown = try await drawnWords(InvitationBanner(model: ok))
        XCTAssertTrue(shown.contains("Maybe"), "the detector must see the buttons: \(shown)")
        let cal = FakeCalendar()
        cal.lookup = .failure(URLError(.notConnectedToInternet))
        let off = try bannerModel(invite(), cal)
        await off.appear()
        XCTAssertEqual(off.state, .offline)
        let offShown = try await drawnWords(InvitationBanner(model: off))
        XCTAssertTrue(offShown.contains("connection"), "the detector must read the note: \(offShown)")
        XCTAssertFalse(offShown.contains("Maybe"), "\(offShown)")
    }

    /// Founder, 2026-11-06: Calendar off draws nothing, not a note; a reply never builds a banner.
    func testCalendarOffDrawsNothingAndARepliesHasNoBanner() async throws {
        let cal = FakeCalendar()
        cal.usable = false
        let m = try bannerModel(invite(), cal)
        await m.appear()
        XCTAssertEqual(m.state, .calendarOff)
        let host = NSHostingView(rootView: InvitationBanner(model: m).environment(\.palette, Palette.light)
            .frame(width: MailboxColumns.detailMin))
        XCTAssertEqual(host.fittingSize.height, 0, accuracy: 0.5, "a Calendar-off banner takes no room")
        let on = try bannerModel(invite(), FakeCalendar())
        await on.appear()
        let drawn = NSHostingView(rootView: InvitationBanner(model: on).environment(\.palette, Palette.light)
            .frame(width: MailboxColumns.detailMin))
        XCTAssertGreaterThan(drawn.fittingSize.height, 20, "the control: an answerable banner takes room")
        let reply = ICSParser.parse("BEGIN:VCALENDAR\r\nMETHOD:REPLY\r\nBEGIN:VEVENT\r\nUID:u1\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n")!
        XCTAssertFalse(InvitationBanner.isShown(for: reply))
        XCTAssertTrue(InvitationBanner.isShown(for: invite()))
    }

    // MARK: fit

    private static let slack: CGFloat = 300

    private func inkBeyond<V: View>(_ content: V, width: CGFloat) throws -> Int {
        let framed = HStack(spacing: 0) {
            content.frame(width: width, alignment: .leading)
            Spacer(minLength: 0)
        }
        .frame(width: width + Self.slack, alignment: .leading)
        let host = NSHostingView(rootView: framed)
        host.frame = NSRect(x: 0, y: 0, width: width + Self.slack, height: max(host.fittingSize.height, 1))
        host.layoutSubtreeIfNeeded()
        let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        let from = Int((width + 2) * CGFloat(rep.pixelsWide) / host.bounds.width)
        var ink = 0
        for y in 0 ..< rep.pixelsHigh {
            for x in from ..< rep.pixelsWide where (rep.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.02 { ink += 1 }
        }
        return ink
    }

    private func bannerModel(_ i: CalendarInvite, _ cal: FakeCalendar?) throws -> InvitationBannerModel {
        InvitationBannerModel(invite: i, accountId: Account.migratedID, messageId: "m1", store: try MailStore(), calendar: cal)
    }

    private func assertFits(_ m: InvitationBannerModel, _ label: String) throws {
        for (name, palette) in [("light", Palette.light), ("dark", Palette.dark)] {
            let view = InvitationBanner(model: m).environment(\.palette, palette)
            XCTAssertEqual(try inkBeyond(view, width: MailboxColumns.detailMin), 0,
                           "\(label), \(name): drew outside a \(MailboxColumns.detailMin)pt pane")
        }
    }

    func testAnswerableBannerStaysInsideTheNarrowestPane() async throws {
        let m = try bannerModel(invite(), FakeCalendar())
        await m.appear()
        XCTAssertEqual(m.state, .answerable(current: nil, sending: nil, error: nil), "the fixture must draw the buttons")
        try assertFits(m, "answerable")
    }

    func testAFullAnswerableBannerStaysInsideTheNarrowestPane() async throws {
        let cal = FakeCalendar()
        let long = String(repeating: "verylongguestname", count: 8) + "@example.com"
        cal.lookup = .success(.found(answer: .yes, summary: "S", start: "2026-11-10T08:00:00-08:00",
                                     end: "2026-11-10T09:00:00-08:00", location: String(repeating: "Room ", count: 60),
                                     guests: (0..<9).map { InviteGuest(email: "\($0)" + long, isOrganizer: $0 == 0) },
                                     meetLink: "https://meet.google.com/abc-defg-hij",
                                     recurrence: ["RRULE:FREQ=WEEKLY;INTERVAL=2;BYDAY=MO,TU,WE,TH,FR;UNTIL=20271231"]))
        let m = try bannerModel(invite(), cal)
        await m.appear()
        XCTAssertNotNil(m.confirmed?.meetLink, "the fixture must draw the Join button")
        try assertFits(m, "answerable with guests, Meet and repeats")
    }

    func testOfflineBannerStaysInsideTheNarrowestPane() async throws {
        let cal = FakeCalendar()
        cal.lookup = .failure(URLError(.notConnectedToInternet))
        let m = try bannerModel(invite(), cal)
        await m.appear()
        XCTAssertEqual(m.state, .offline)
        try assertFits(m, "offline")
    }

    func testAThousandCharacterSummaryStaysInsideTheNarrowestPane() async throws {
        let long = String(repeating: "Quarterly planning offsite ", count: 40).prefix(1_024)
        let i = invite(summary: String(long), location: String(long))
        for cal in [FakeCalendar?.none, FakeCalendar()] {
            let m = try bannerModel(i, cal)
            await m.appear()
            try assertFits(m, "long summary, calendar \(cal == nil ? "off" : "on")")
        }
    }

    func testALongFileSummaryInAButtonlessStateStaysInsideTheNarrowestPane() async throws {
        let long = String(String(repeating: "Quarterly planning offsite ", count: 40).prefix(1_024))
        let cal = FakeCalendar()
        cal.lookup = .success(.notOnCalendar)
        let m = try bannerModel(invite(summary: long, location: long), cal)
        await m.appear()
        XCTAssertEqual(m.state, .notOnCalendar, "the fixture must be a buttonless state with the calendar on")
        try assertFits(m, "notOnCalendar, long file summary")
    }
}
