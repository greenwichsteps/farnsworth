import SwiftUI
import AppKit
import MailStore

/// The calendar invitation above an email's body (GRE-382), under the header and the other bars.
///
/// The .ics is untrusted and a forged email can carry a real event's UID and organizer, so while buttons
/// are offered the text beside them is GOOGLE's (`shownDetails`), never the file's. Every file string goes
/// through `Text(verbatim:)`: nothing in it becomes a link.
struct InvitationBanner: View {
    @Environment(\.palette) private var palette
    @Environment(\.calendarAnswering) private var calendar
    private let invite: CalendarInvite
    private let accountId: String
    private let messageId: String
    private let store: MailStore?
    /// True for a model handed in by a test: the view then drives that one and builds none.
    private let injected: Bool
    @State private var model: InvitationBannerModel?

    init(invite: CalendarInvite, accountId: String, messageId: String, store: MailStore) {
        self.invite = invite; self.accountId = accountId; self.messageId = messageId; self.store = store
        injected = false
    }

    /// Tests drive the states through a model they built with a fake Calendar.
    init(model: InvitationBannerModel) {
        invite = model.invite; accountId = ""; messageId = ""; store = nil
        injected = true
        _model = State(initialValue: model)
    }

    private var state: InvitationBannerModel.State { model?.state ?? .loading }

    var body: some View {
        // The model's invite is the one it verified; the stored one only until the model exists.
        let shown = model?.invite ?? invite
        let details = Self.shownDetails(invite: shown, confirmed: model?.confirmed)
        // The container always exists so its `.task` runs; the card is drawn only in a drawn state, and
        // carries its own gap below (MessageView stacks the banner with no spacing of its own).
        ZStack(alignment: .topLeading) {
            if InvitationBannerModel.isDrawn(state) {
                card(shown: shown, details: details).padding(.bottom, Space.s2)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .task(id: Self.taskID(messageId: messageId, invite: invite)) {
            // An injected model (tests) is driven by its owner; re-asking here would reset it to loading.
            guard let store, !injected else { return }
            let m = InvitationBannerModel(invite: invite, accountId: accountId, messageId: messageId,
                                          store: store, calendar: calendar)
            model = m
            await m.appear()
        }
    }

    /// Whether MessageView builds a banner at all: only an invitation (REQUEST) draws one; a reply or a
    /// cancellation email says everything itself.
    static func isShown(for invite: CalendarInvite) -> Bool { invite.method == .request }

    private func card(shown: CalendarInvite, details: (title: String, time: String?, location: String?)) -> some View {
        let confirmed = model?.confirmed
        return HStack(alignment: .top, spacing: Space.s3) {
            if let tile = Self.tileText(invite: shown, confirmed: confirmed) {
                DateTile(month: tile.month, day: tile.day)
            }
            VStack(alignment: .leading, spacing: Space.s2) {
                HStack(alignment: .firstTextBaseline, spacing: Space.s2) {
                    Text(verbatim: details.title)
                        .font(DSFont.sans(FontSize.base, weight: .semibold))
                        .foregroundStyle(palette.accent.color)
                        .lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true)
                    if model?.showsUpdated == true {
                        Text("Updated")
                            .font(DSFont.sans(FontSize.xs, weight: .medium))
                            .foregroundStyle(palette.textMuted.color)
                    }
                }
                Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: Space.s3, verticalSpacing: Space.s1) {
                    if let time = details.time { field("When") { value(time) } }
                    if let repeats = confirmed?.repeats { field("Repeats") { value(repeats) } }
                    if let location = details.location { field("Where") { value(location) } }
                    if let guests = model?.guests, !guests.isEmpty {
                        field("Guests") { GuestList(guests: guests) }
                    } else if let organizer = Self.organizerText(shown, confirmed: confirmed) {
                        field("Organizer") { value(organizer) }
                    }
                }
                answerRow
            }
        }
        .padding(Space.s3)
        .frame(maxWidth: .infinity, alignment: .leading)
        // A tint, not `surfaceRaised`: in light mode that fill is the pane's own colour (GRE-432 lesson 1).
        .background(RoundedRectangle(cornerRadius: Radius.md).fill(palette.accentTint.color.opacity(0.5)))
    }

    private func field<V: View>(_ label: String, @ViewBuilder _ content: () -> V) -> some View {
        GridRow {
            Text(label)
                .font(DSFont.sans(FontSize.xs, weight: .medium))
                .foregroundStyle(palette.textMuted.color)
                .gridColumnAlignment(.trailing)
            content()
        }
    }

    private func value(_ text: String) -> some View {
        Text(verbatim: text)
            .font(DSFont.sans(FontSize.sm))
            .foregroundStyle(palette.text.color)
            .lineLimit(2)
            .fixedSize(horizontal: false, vertical: true)
    }

    /// A changed invite under the same message id rebuilds the model.
    static func taskID(messageId: String, invite: CalendarInvite) -> String {
        "\(messageId)|\(invite.uid)|\(invite.sequence)"
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(DSFont.sans(FontSize.sm))
            .foregroundStyle(palette.textMuted.color)
            .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private var answerRow: some View {
        switch state {
        case .loading, .checking, .replyOrCancel, .calendarOff:
            EmptyView()   // no buttons while Google is asked: no flash of a wrong answer
        case .cancelled:
            note("This event was canceled.")
        case .notGuest:
            note("You're not a guest on this invitation.")
        case .mismatch:
            note("This invitation doesn't match your Google Calendar.")
        case .notOnCalendar:
            VStack(alignment: .leading, spacing: Space.s1) {
                note("This invitation isn't in your Google Calendar.")
                Button("Open Google Calendar") {
                    NSWorkspace.shared.open(URL(string: "https://calendar.google.com/")!)
                }
                .buttonStyle(InvitationBannerButtonStyle())
            }
        case .lookupFailed:
            VStack(alignment: .leading, spacing: Space.s1) {
                note("Couldn't reach Google Calendar.")
                Button("Try Again") { Task { await model?.retry() } }
                    .buttonStyle(InvitationBannerButtonStyle())
            }
        case .offline:
            VStack(alignment: .leading, spacing: Space.s1) {
                note("Needs a connection")
                Button("Try Again") { Task { await model?.retry() } }
                    .buttonStyle(InvitationBannerButtonStyle())
            }
        case let .answerable(current, sending, error):
            VStack(alignment: .leading, spacing: Space.s1) {
                // The Join button wraps under the answers where the pane is too narrow for both.
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: Space.s3) {
                        answers(current: current, sending: sending)
                        joinButton(model?.confirmed?.meetLink)
                    }
                    VStack(alignment: .leading, spacing: Space.s2) {
                        answers(current: current, sending: sending)
                        joinButton(model?.confirmed?.meetLink)
                    }
                }
                if let error {
                    Text(error)
                        .font(DSFont.sans(FontSize.sm))
                        .foregroundStyle(palette.danger.color)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    /// Yes | Maybe | No as one segmented control: the current answer filled with the accent.
    private func answerButtons(current: InviteAnswer?, sending: InviteAnswer?, enabled: Bool) -> some View {
        HStack(spacing: 0) {
            ForEach(Array(InviteAnswer.allCases.enumerated()), id: \.element) { index, a in
                if index > 0 { Rectangle().fill(palette.border.color).frame(width: 1) }
                Button(Self.caption(a)) { Task { await model?.answer(a) } }
                    .buttonStyle(AnswerSegmentStyle(selected: (sending ?? current) == a))
                    .disabled(!enabled)
            }
        }
        .fixedSize()
        .clipShape(RoundedRectangle(cornerRadius: Radius.sm))
        .overlay(RoundedRectangle(cornerRadius: Radius.sm).stroke(palette.border.color, lineWidth: 1))
    }

    private func answers(current: InviteAnswer?, sending: InviteAnswer?) -> some View {
        HStack(spacing: Space.s2) {
            answerButtons(current: current, sending: sending, enabled: sending == nil)
            if sending != nil { ProgressView().controlSize(.small) }
        }
    }

    @ViewBuilder
    private func joinButton(_ url: URL?) -> some View {
        if let url {
            Button {
                NSWorkspace.shared.open(url)
            } label: {
                Label("Join Google Meet", systemImage: "video.fill")
            }
            .buttonStyle(JoinButtonStyle())
        }
    }

    static func caption(_ a: InviteAnswer) -> String {
        switch a { case .yes: "Yes"; case .maybe: "Maybe"; case .no: "No" }
    }

    // MARK: What is shown

    /// The title, time and location the banner draws. With Google's copy (`confirmed`, which is when answer
    /// buttons show) EVERYTHING comes from Google and nothing from the file: its summary or "Invitation",
    /// its start to end (its start alone when the end is missing or unreadable, no line when the start is),
    /// its location. Without it the file's own details show (no buttons are offered then).
    static func shownDetails(invite: CalendarInvite, confirmed: InvitationBannerModel.Confirmed?,
                             zone: TimeZone = .current, locale: Locale = .current)
        -> (title: String, time: String?, location: String?) {
        guard let confirmed else {
            return (nonEmpty(invite.summary) ?? "Invitation", timeText(invite, zone: zone, locale: locale),
                    nonEmpty(invite.location))
        }
        let time = rangeText(start: confirmed.start.flatMap(parseGoogleTime), end: confirmed.end.flatMap(parseGoogleTime),
                             zone: zone, locale: locale)
        return (nonEmpty(confirmed.summary) ?? "Invitation", time, nonEmpty(confirmed.location))
    }

    /// The organizer's name or address from the file; with Google's copy confirmed, the verified address only
    /// (the file's display name is unverified text). Shown only where Google's guest list is not.
    static func organizerText(_ invite: CalendarInvite, confirmed: InvitationBannerModel.Confirmed?) -> String? {
        guard let who = invite.organizer else { return nil }
        if confirmed != nil { return who.email }
        return who.name.flatMap { $0.isEmpty ? nil : $0 } ?? who.email
    }

    /// The weekday (1 = Sunday) of Google's start: in `zone` for a timed event, as written for an all-day one.
    static func weekday(ofGoogleStart start: String?, zone: TimeZone = .current) -> Int? {
        var c = Calendar(identifier: .gregorian)
        switch start.flatMap(parseGoogleTime) {
        case let .time(d)?:
            c.timeZone = zone
            return c.component(.weekday, from: d)
        case let .date(y, m, d)?:
            guard let day = utcCalendar.date(from: DateComponents(year: y, month: m, day: d)) else { return nil }
            return utcCalendar.component(.weekday, from: day)
        case nil:
            return nil
        }
    }

    /// The date tile's "NOV" and "16", from the same start the When line uses (Google's when confirmed).
    static func tileText(invite: CalendarInvite, confirmed: InvitationBannerModel.Confirmed?,
                         zone: TimeZone = .current, locale: Locale = .current) -> (month: String, day: String)? {
        let start = confirmed.map { $0.start.flatMap(parseGoogleTime) } ?? invite.start
        let date: Date
        let tz: TimeZone
        switch start {
        case nil: return nil
        case let .time(d)?: date = d; tz = zone
        case let .date(y, m, d)?:
            guard let day = utcCalendar.date(from: DateComponents(year: y, month: m, day: d)) else { return nil }
            date = day; tz = TimeZone(identifier: "UTC")!
        }
        let f = DateFormatter()
        f.timeZone = tz; f.locale = locale
        f.setLocalizedDateFormatFromTemplate("MMM")
        let month = f.string(from: date).uppercased()
        f.setLocalizedDateFormatFromTemplate("d")
        return (month, f.string(from: date))
    }

    private static func nonEmpty(_ s: String?) -> String? {
        guard let s, !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return s
    }

    /// Google's `dateTime` ("2026-11-16T10:00:00-08:00", fractions allowed) or `date` ("2026-11-18").
    static func parseGoogleTime(_ s: String) -> CalendarInvite.When? {
        if let date = try? Date(s, strategy: .iso8601) { return .time(date) }
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = f.date(from: s) { return .time(date) }
        let parts = s.split(separator: "-", omittingEmptySubsequences: false)
        if parts.count == 3, parts[0].count == 4, parts[1].count == 2, parts[2].count == 2,
           let y = Int(parts[0]), let m = Int(parts[1]), let d = Int(parts[2]),
           (1...12).contains(m), (1...31).contains(d) {
            return .date(year: y, month: m, day: d)
        }
        return nil
    }

    /// "Thu, Nov 6", or "Thu, Nov 6 to Sat, Nov 8" (DTEND of an all-day event is exclusive); timed events
    /// "Nov 6, 2026, 10:00 to 11:00 AM" in the user's zone. Nil without a start.
    static func timeText(_ invite: CalendarInvite, zone: TimeZone = .current,
                         locale: Locale = .current) -> String? {
        rangeText(start: invite.start, end: invite.end, zone: zone, locale: locale)
    }

    /// The one formatter for a start and an optional end, from the file or from Google.
    static func rangeText(start: CalendarInvite.When?, end: CalendarInvite.When?, zone: TimeZone,
                          locale: Locale) -> String? {
        switch start {
        case nil:
            return nil
        case let .date(y, m, d)?:
            let first = dayText(y, m, d, locale: locale)
            if case let .date(ey, em, ed)? = end, let last = dayBefore(ey, em, ed),
               (last.year, last.month, last.day) > (y, m, d) {
                return first + " to " + dayText(last.year, last.month, last.day, locale: locale)
            }
            return first
        case let .time(start)?:
            guard case let .time(end)? = end, end > start else {
                return timedText(start, zone: zone, locale: locale)
            }
            let f = DateIntervalFormatter()
            f.dateStyle = .medium; f.timeStyle = .short
            f.timeZone = zone; f.locale = locale
            return f.string(from: start, to: end)
        }
    }

    private static func timedText(_ date: Date, zone: TimeZone, locale: Locale) -> String {
        let f = DateFormatter()
        f.dateStyle = .medium; f.timeStyle = .short
        f.timeZone = zone; f.locale = locale
        return f.string(from: date)
    }

    private static var utcCalendar: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        return c
    }

    private static func dayText(_ y: Int, _ m: Int, _ d: Int, locale: Locale) -> String {
        guard let date = utcCalendar.date(from: DateComponents(year: y, month: m, day: d)) else { return "" }
        let f = DateFormatter()
        f.timeZone = TimeZone(identifier: "UTC")!
        f.locale = locale
        f.setLocalizedDateFormatFromTemplate("EEEMMMd")
        return f.string(from: date)
    }

    private static func dayBefore(_ y: Int, _ m: Int, _ d: Int) -> (year: Int, month: Int, day: Int)? {
        let c = utcCalendar
        guard let date = c.date(from: DateComponents(year: y, month: m, day: d)),
              let prev = c.date(byAdding: .day, value: -1, to: date) else { return nil }
        let p = c.dateComponents([.year, .month, .day], from: prev)
        guard let py = p.year, let pm = p.month, let pd = p.day else { return nil }
        return (py, pm, pd)
    }
}

/// A text action in the banner, the accent colour like `RemoteImagesBar`'s.
private struct InvitationBannerButtonStyle: ButtonStyle {
    @Environment(\.palette) private var palette

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(DSFont.sans(FontSize.sm, weight: .medium))
            .foregroundStyle(configuration.isPressed ? palette.accentPress.color : palette.accent.color)
            .contentShape(Rectangle())
    }
}

/// One segment of Yes | Maybe | No.
private struct AnswerSegmentStyle: ButtonStyle {
    @Environment(\.palette) private var palette
    @Environment(\.isEnabled) private var isEnabled
    let selected: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(DSFont.sans(FontSize.sm, weight: .medium))
            .foregroundStyle(selected ? palette.onSelection.color : palette.text.color)
            .padding(.horizontal, Space.s3).padding(.vertical, Space.s1)
            .frame(minWidth: 52)
            .background(selected ? palette.accent.color : palette.surface.color)
            .opacity(isEnabled ? (configuration.isPressed ? 0.8 : 1) : 0.5)
            .contentShape(Rectangle())
    }
}

/// "Join Google Meet": filled with the accent, as Google's own invitation draws it.
private struct JoinButtonStyle: ButtonStyle {
    @Environment(\.palette) private var palette

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(DSFont.sans(FontSize.sm, weight: .medium))
            .foregroundStyle(palette.onAccent.color)
            .padding(.horizontal, Space.s3).padding(.vertical, Space.s1)
            .background(RoundedRectangle(cornerRadius: Radius.sm)
                .fill(configuration.isPressed ? palette.accentPress.color : palette.accent.color))
            .fixedSize()
            .contentShape(Rectangle())
    }
}

/// A calendar page: the month on an accent band, the day under it.
private struct DateTile: View {
    @Environment(\.palette) private var palette
    let month: String
    let day: String

    var body: some View {
        VStack(spacing: 0) {
            Text(verbatim: month)
                .font(DSFont.sans(9, weight: .bold))
                .foregroundStyle(palette.onAccent.color)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 2)
                .background(palette.accent.color)
            Text(verbatim: day)
                .font(DSFont.sans(FontSize.lg, weight: .semibold))
                .foregroundStyle(palette.text.color)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(width: 40, height: 44)
        .background(palette.surface.color)
        .clipShape(RoundedRectangle(cornerRadius: Radius.sm))
        .overlay(RoundedRectangle(cornerRadius: Radius.sm).stroke(palette.border.color, lineWidth: 1))
    }
}

/// Google's guests, each with its answer: the organizer and the user first, at most `shown`, then a count.
struct GuestList: View {
    @Environment(\.palette) private var palette
    let guests: [InviteGuest]
    static let shown = 5

    /// Organizer, then you, then the rest in Google's order.
    static func ordered(_ guests: [InviteGuest]) -> [InviteGuest] {
        guests.filter(\.isOrganizer) + guests.filter { $0.isYou && !$0.isOrganizer }
            + guests.filter { !$0.isOrganizer && !$0.isYou }
    }

    var body: some View {
        let all = Self.ordered(guests)
        VStack(alignment: .leading, spacing: 2) {
            ForEach(Array(all.prefix(Self.shown).enumerated()), id: \.offset) { _, guest in
                HStack(alignment: .firstTextBaseline, spacing: Space.s1) {
                    icon(guest.answer)
                    Text(verbatim: Self.label(guest))
                        .font(DSFont.sans(FontSize.sm))
                        .foregroundStyle(palette.text.color)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if guest.isOrganizer {
                        Text("organizer")
                            .font(DSFont.sans(FontSize.xs))
                            .foregroundStyle(palette.textMuted.color)
                            .fixedSize()
                    }
                }
            }
            if all.count > Self.shown {
                Text("and \(all.count - Self.shown) more")
                    .font(DSFont.sans(FontSize.xs))
                    .foregroundStyle(palette.textMuted.color)
            }
        }
    }

    /// "You" for the user; else Google's name, else the address.
    static func label(_ g: InviteGuest) -> String {
        if g.isYou { return "You" }
        if let name = g.name, !name.trimmingCharacters(in: .whitespaces).isEmpty { return name }
        return g.email
    }

    private func icon(_ answer: InviteAnswer?) -> some View {
        let (name, color): (String, Color) = switch answer {
        case .yes?: ("checkmark.circle.fill", palette.success.color)
        case .maybe?: ("questionmark.circle.fill", palette.accent.color)
        case .no?: ("xmark.circle.fill", palette.danger.color)
        case nil: ("circle", palette.textMuted.color)
        }
        return Image(systemName: name)
            .font(.system(size: FontSize.xs))
            .foregroundStyle(color)
            .accessibilityLabel(Self.answerWord(answer))
    }

    static func answerWord(_ a: InviteAnswer?) -> String {
        switch a { case .yes?: "Going"; case .maybe?: "Maybe"; case .no?: "Not going"; case nil: "No answer yet" }
    }
}
