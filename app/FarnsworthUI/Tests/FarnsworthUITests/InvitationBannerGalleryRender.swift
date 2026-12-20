import XCTest
import SwiftUI
import MailStore
@testable import FarnsworthUI

/// The invitation banner's states, drawn as the reading pane draws them, at a roomy and the narrowest pane
/// width, one picture per appearance (GRE-382 redesign, founder 2026-11-06). A picture, not a check: it
/// runs only when `FW_RENDER_DIR` asks for one.
@MainActor
final class InvitationBannerGalleryRender: XCTestCase {
    private func invite(_ extra: String = "", summary: String = "Weekly planning",
                        start: String = "DTSTART:20261116T180000Z", end: String = "DTEND:20261116T183000Z") -> CalendarInvite {
        let text = ["BEGIN:VCALENDAR", "METHOD:REQUEST", "BEGIN:VEVENT", "UID:u1", "SUMMARY:\(summary)", start, end,
                    "ORGANIZER;CN=Lee Wang:mailto:lee@greystoneco.example",
                    "ATTENDEE;CN=Lee:mailto:pat_quinn@gmail.com", extra, "END:VEVENT", "END:VCALENDAR"]
            .filter { !$0.isEmpty }.joined(separator: "\r\n") + "\r\n"
        return ICSParser.parse(text)!
    }

    private static let twoGuests = [
        InviteGuest(email: "lee@greystoneco.example", answer: .yes, isOrganizer: true),
        InviteGuest(email: "pat_quinn@gmail.com", isYou: true),
    ]

    private func model(_ i: CalendarInvite, _ lookup: Result<InviteLookup, Error>) async throws -> InvitationBannerModel {
        let cal = FakeCalendar()
        cal.addressesList = ["pat_quinn@gmail.com"]
        cal.lookup = lookup
        let m = InvitationBannerModel(invite: i, accountId: Account.migratedID, messageId: "m1",
                                      store: try MailStore(), calendar: cal)
        await m.appear()
        return m
    }

    private func states() async throws -> [(String, InvitationBannerModel)] {
        let weekly = try await model(invite(), .success(.found(
            answer: nil, summary: "Weekly planning", start: "2026-11-16T10:00:00-08:00",
            end: "2026-11-16T10:30:00-08:00", guests: Self.twoGuests, meetLink: "https://meet.google.com/abc-defg-hij",
            recurrence: ["RRULE:FREQ=WEEKLY;WKST=SU;COUNT=4;BYDAY=MO"])))
        let many = (1...9).map { InviteGuest(email: "guest\($0)@example.com", name: $0 == 2 ? "Robin S" : nil,
                                             answer: [.yes, .no, .maybe, nil][$0 % 4]) }
        let accepted = try await model(invite(summary: "Quarterly planning"), .success(.found(
            answer: .yes, summary: "Quarterly planning", start: "2026-11-10T08:00:00-08:00",
            end: "2026-11-10T09:00:00-08:00", location: "Conference room 4B, 12 Example Street",
            guests: [Self.twoGuests[0], InviteGuest(email: "pat_quinn@gmail.com", answer: .yes, isYou: true)] + many,
            meetLink: "https://meet.google.com/abc-defg-hij")))
        let allDay = try await model(invite(start: "DTSTART;VALUE=DATE:20261118", end: "DTEND;VALUE=DATE:20261119"),
                                     .success(.found(answer: .maybe, summary: "Team offsite",
                                                     start: "2026-11-18", end: "2026-11-19", guests: Self.twoGuests,
                                                     recurrence: ["RRULE:FREQ=DAILY;COUNT=3"])))
        let occurrence = try await model(invite(), .success(.found(
            answer: .no, summary: "Weekly planning", start: "2026-11-23T11:00:00-08:00",
            end: "2026-11-23T11:30:00-08:00", guests: Self.twoGuests, isOccurrence: true)))
        let missing = try await model(invite(), .success(.notOnCalendar))
        let offline = try await model(invite(), .failure(URLError(.notConnectedToInternet)))
        return [("Weekly series, no answer yet", weekly), ("Accepted, 11 guests, location", accepted),
                ("All-day, daily", allDay), ("One occurrence, declined", occurrence),
                ("Not in Google Calendar", missing), ("Offline", offline)]
    }

    private func gallery(_ items: [(String, InvitationBannerModel)], palette: Palette) -> some View {
        HStack(alignment: .top, spacing: 32) {
            ForEach([CGFloat(600), MailboxColumns.detailMin], id: \.self) { width in
                VStack(alignment: .leading, spacing: 14) {
                    Text("\(Int(width)) pt pane").font(.system(size: 13, weight: .semibold)).foregroundStyle(palette.text.color)
                    ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(item.0).font(.system(size: 11)).foregroundStyle(palette.textMuted.color)
                            InvitationBanner(model: item.1).frame(width: width - 2 * Space.s4)
                        }
                    }
                }
            }
        }
        .padding(20)
        .background(palette.surface.color)
        .environment(\.palette, palette)
    }

    func testRenderEveryBannerState() async throws {
        guard let out = ProcessInfo.processInfo.environment["FW_RENDER_DIR"] else {
            throw XCTSkip("a picture only: set FW_RENDER_DIR")
        }
        let items = try await states()
        for (name, palette, look) in [("light", Palette.light, NSAppearance.Name.aqua), ("dark", Palette.dark, .darkAqua)] {
            let host = NSHostingView(rootView: gallery(items, palette: palette))
            host.appearance = NSAppearance(named: look)
            host.frame = NSRect(origin: .zero, size: host.fittingSize)
            host.layoutSubtreeIfNeeded()
            let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            try XCTUnwrap(rep.representation(using: .png, properties: [:]))
                .write(to: URL(fileURLWithPath: out).appendingPathComponent("invitation-banner-\(name).png"))
        }
    }
}
