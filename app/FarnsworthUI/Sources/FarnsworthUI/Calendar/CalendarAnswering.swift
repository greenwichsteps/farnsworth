import SwiftUI
import MailStore

/// The banner's seam to Google Calendar (GRE-382). The app target's LiveCalendarAnswering implements it.
public protocol CalendarAnswering: Sendable {
    /// Whether Calendar is switched on and granted for this account.
    func isUsable(accountId: String) async -> Bool
    /// The account's address and its send-as aliases; nil when they could not be read (a send-as failure,
    /// say), which is NOT "no match": the model then lets Google's self attendee decide.
    func addresses(accountId: String) async -> [String]?
    /// The user's current answer on Google's copy; `.notOnCalendar` when Google has no such event.
    /// Google lets a token answer only as its OWN attendee (the event's `self: true` entry; anything else
    /// fails 400 omittedAttendeesSpecified, verified live 2026-11-05), so implementations read and write the
    /// self attendee. `email` is the .ics guest address the model matched and is a hint only.
    func currentAnswer(accountId: String, invite: CalendarInvite, email: String) async throws -> InviteLookup
    /// Same rule as `currentAnswer`: the write goes to the event's self attendee; `email` is a hint only.
    /// Implementations must re-fetch the event here and throw when its organizer differs from the invite's
    /// (defense in depth: the model already checks, but the write is the last line).
    func answer(accountId: String, invite: CalendarInvite, email: String, _ answer: InviteAnswer) async throws
}

public enum InviteAnswer: String, Sendable, CaseIterable {
    case yes, maybe, no

    /// Google's attendee `responseStatus`; "needsAction" and anything unknown is no answer.
    public init?(googleStatus: String) {
        switch googleStatus {
        case "accepted": self = .yes
        case "tentative": self = .maybe
        case "declined": self = .no
        default: return nil
        }
    }

    /// The `responseStatus` Google is sent (it equals `CalendarAnswer.rawValue`).
    public var googleStatus: String {
        switch self { case .yes: "accepted"; case .maybe: "tentative"; case .no: "declined" }
    }
}

/// One guest on Google's copy of the event, for the banner's guest list.
public struct InviteGuest: Equatable, Sendable {
    public let email: String
    /// Google's display name: organizer- or contact-authored text, cleaned before it is shown.
    public let name: String?
    public let answer: InviteAnswer?
    public let isOrganizer: Bool
    /// The event's self attendee: the user.
    public let isYou: Bool

    public init(email: String, name: String? = nil, answer: InviteAnswer? = nil, isOrganizer: Bool = false,
                isYou: Bool = false) {
        self.email = email; self.name = name; self.answer = answer; self.isOrganizer = isOrganizer; self.isYou = isYou
    }
}

public enum InviteLookup: Equatable, Sendable {
    case notOnCalendar
    /// Why this account cannot answer the found event, decided by ONE predicate (`CalendarEvent.answerRefusal`)
    /// that the write uses too: a forged email can carry a real event's UID, so the organizer must match the
    /// file's; a cancelled event or one with no self attendee cannot be answered either.
    public enum Refusal: Equatable, Sendable { case organizerMismatch, cancelled, noSelfAttendee }
    /// `summary`, `start`, `end` and `location` are Google's copy (times are its `dateTime` or `date` string
    /// as given). `sequence` is Google's, the only revision number the banner trusts. `guests`, `meetLink`
    /// (its `hangoutLink`, unvalidated), `recurrence` (RRULE lines) and `isOccurrence` are Google's too.
    case found(answer: InviteAnswer?, refusal: Refusal? = nil, summary: String?, start: String?,
               end: String? = nil, location: String? = nil, sequence: Int? = nil, guests: [InviteGuest] = [],
               meetLink: String? = nil, recurrence: [String] = [], isOccurrence: Bool = false)
}

private struct CalendarAnsweringKey: EnvironmentKey {
    nonisolated(unsafe) static let defaultValue: (any CalendarAnswering)? = nil
}

public extension EnvironmentValues {
    /// Nil until the app target injects one: the banner then shows `.calendarOff`.
    var calendarAnswering: (any CalendarAnswering)? {
        get { self[CalendarAnsweringKey.self] }
        set { self[CalendarAnsweringKey.self] = newValue }
    }
}
