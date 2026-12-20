import Foundation

/// Seam for Gmail's vacation auto-responder (GRE-207's UI half, a GRE-184 pane). The app injects a
/// live implementation wrapping the foundation `VacationResponder`; `FarnsworthUI` stays
/// `MailStore`-only, the same wall as `Searching` and `MutationFlushing`.
///
/// Every call names its account (founder, 2026-09-29): Gmail keeps one responder per mailbox, and
/// this seam used to be built from the first account's credentials alone, so Settings > Vacation
/// read and wrote that account whichever mailboxes were signed in.
public protocol VacationResponding: Sendable {
    func get(accountId: String) async throws -> VacationAutoReply
    /// Returns what Gmail holds AFTER the write, which is what the form then shows. The endpoint is a
    /// full PUT, so the value handed in must be a complete responder and never a patch.
    @discardableResult
    func update(_ reply: VacationAutoReply, accountId: String) async throws -> VacationAutoReply
}

/// Gmail's saved auto-responder, as the UI holds it.
public struct VacationAutoReply: Sendable, Equatable {
    public var enabled: Bool
    public var subject: String
    /// The plain-text message. Gmail stores a plain-text body AND an HTML one.
    public var body: String
    public var restrictToContacts: Bool
    public var restrictToDomain: Bool
    public var start: Date?
    public var end: Date?
    /// Gmail's HTML body, carried through rather than shown.
    ///
    /// Gmail PREFERS it when both exist, so it is not decoration: a responder written in Gmail web has
    /// one, and a save that edited the plain text while putting this back unchanged would leave every
    /// recipient reading the OLD message with the UI showing the new one. `VacationRules.payload`
    /// is where that is resolved.
    public var bodyHTML: String?

    public init(enabled: Bool = false, subject: String = "", body: String = "",
                restrictToContacts: Bool = false, restrictToDomain: Bool = false,
                start: Date? = nil, end: Date? = nil, bodyHTML: String? = nil) {
        self.enabled = enabled
        self.subject = subject
        self.body = body
        self.restrictToContacts = restrictToContacts
        self.restrictToDomain = restrictToDomain
        self.start = start
        self.end = end
        self.bodyHTML = bodyHTML
    }
}

/// The responder's window as the calendar days the form shows.
///
/// Gmail stores two INSTANTS and replies only to mail received after `start` and before `end` (API
/// reference, read 2026-12-19). Gmail's help says the reply ends at 11:59 PM on the last day, so the
/// instant that covers a last day is the midnight AFTER it. Saving the midnight that begins it, as this
/// form did until 2026-12-19, sent no reply on the whole last day.
///
/// Days are written as midnights in the Mac's time zone, which is right by the documented rule wherever
/// the mailbox was set up. Which zone Gmail's own web form uses is documented nowhere, so an instant
/// that is exactly midnight UTC, and not midnight here, is READ as a UTC day. That is an assumption; it
/// affects only the day shown, because an instant is never rewritten unless the person picks another day.
public extension VacationAutoReply {
    /// The first day, as midnight here. Nil when there is none.
    func firstDay(in calendar: Calendar = .current) -> Date? {
        start.map { Self.day(holding: $0, boundary: $0, calendar) }
    }

    /// The last day that gets replies, as midnight here. Nil when the responder has no end.
    func lastDay(in calendar: Calendar = .current) -> Date? {
        end.map { Self.day(holding: $0.addingTimeInterval(-0.001), boundary: $0, calendar) }
    }

    /// Picking the day already shown changes nothing, so it cannot move an instant Gmail wrote.
    mutating func setFirstDay(_ day: Date, in calendar: Calendar = .current) {
        guard firstDay(in: calendar) != calendar.startOfDay(for: day) else { return }
        start = calendar.startOfDay(for: day)
    }

    /// Nil removes the end.
    mutating func setLastDay(_ day: Date?, in calendar: Calendar = .current) {
        guard let day else { end = nil; return }
        guard lastDay(in: calendar) != calendar.startOfDay(for: day) else { return }
        end = Self.midnight(days: 1, after: day, calendar)
    }

    /// What "Last day" starts at when it is switched on: a week after the first day.
    func suggestedLastDay(today: Date = Date(), in calendar: Calendar = .current) -> Date {
        Self.midnight(days: 7, after: firstDay(in: calendar) ?? today, calendar)
    }

    /// By calendar, never by adding 86,400 seconds: the days the clocks change are 23 or 25 hours long.
    private static func midnight(days: Int, after day: Date, _ calendar: Calendar) -> Date {
        let start = calendar.startOfDay(for: day)
        return calendar.startOfDay(for: calendar.date(byAdding: .day, value: days, to: start) ?? start)
    }

    private static func day(holding moment: Date, boundary: Date, _ calendar: Calendar) -> Date {
        var utc = calendar
        utc.timeZone = .gmt
        guard calendar.startOfDay(for: boundary) != boundary, utc.startOfDay(for: boundary) == boundary
        else { return calendar.startOfDay(for: moment) }
        // Noon, so a zone whose clocks change at midnight still lands inside the same day.
        var parts = utc.dateComponents([.era, .year, .month, .day], from: moment)
        parts.hour = 12
        return calendar.date(from: parts).map(calendar.startOfDay(for:)) ?? calendar.startOfDay(for: moment)
    }
}

/// The three rules that keep a save from doing something the user did not ask for.
///
/// Pure, because every one of them is a judgement about the user's data rather than about layout, and
/// the pane that applies them cannot be run in the suite.
public enum VacationRules {
    /// What to PUT, built from what Gmail returned rather than from a fresh value.
    ///
    /// `users.settings.updateVacation` is a FULL PUT: anything absent from the body is cleared. The
    /// obvious version of this pane, a toggle that writes `enabled` on its own, would silently delete
    /// the user's saved message. So the payload is the loaded responder with the form's edits applied,
    /// and the pane must have loaded before it can save at all.
    ///
    /// The one field that is NOT carried through is the HTML body, and only when the message changed:
    /// Gmail prefers HTML over plain text, so keeping it would send the old message forever. Clearing
    /// it makes Gmail fall back to the text the user just typed, which is what they can see.
    public static func payload(draft: VacationAutoReply, loaded: VacationAutoReply) -> VacationAutoReply {
        var out = draft
        out.bodyHTML = draft.body == loaded.body ? loaded.bodyHTML : nil
        return out
    }

    /// Whether Farnsworth can edit this responder's message without throwing away what Gmail holds.
    ///
    /// False for a message that exists ONLY as HTML: the editor would show an empty box, and saving
    /// that would replace a real auto-reply with a blank one. The pane shows the rest of the settings
    /// and refuses the message, which is the bargain `ComposeWindow` already strikes with a draft
    /// carrying attachments (GRE-296).
    public static func canEditMessage(_ reply: VacationAutoReply) -> Bool {
        guard let html = reply.bodyHTML, !html.isEmpty else { return true }
        return !reply.body.isEmpty
    }

    /// Why this responder cannot be saved, in a sentence, or nil when it can.
    public static func blocker(_ draft: VacationAutoReply) -> String? {
        // Turning it on with nothing to send would auto-reply to everyone who writes with a blank
        // message. Gmail is content to do that; there is no reason we should help.
        if draft.enabled, draft.subject.isEmpty, draft.body.isEmpty,
           draft.bodyHTML?.isEmpty ?? true {
            return "Add a subject or a message before turning the responder on."
        }
        // By day, because that is what the form shows, and by instant, because Gmail refuses a start that
        // does not precede the end.
        if let first = draft.firstDay(), let last = draft.lastDay(), let start = draft.start, let end = draft.end,
           last < first || end <= start {
            return "The last day is before the first day."
        }
        return nil
    }
}

/// No-op default for tests and previews, and for Settings before the account is signed in.
public struct NoVacation: VacationResponding {
    public init() {}
    public func get(accountId: String) async throws -> VacationAutoReply { VacationAutoReply() }
    @discardableResult
    public func update(_ reply: VacationAutoReply, accountId: String) async throws -> VacationAutoReply { reply }
}
