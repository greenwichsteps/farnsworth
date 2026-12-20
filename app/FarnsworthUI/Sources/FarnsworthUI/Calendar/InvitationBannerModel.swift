import Foundation
import Observation
import MailStore

/// What the invitation banner above an email shows and does (GRE-382). The .ics is untrusted: this model
/// only decides a state; Google's copy of the event is the source of truth for the user's answer.
@MainActor @Observable
final class InvitationBannerModel {
    enum State: Equatable {
        /// Before the first `appear()` decides anything: nothing is drawn, so a banner that turns out to
        /// be `calendarOff` never flashes.
        case checking
        /// A guest's reply or an organizer's cancellation: the email says it all (Gmail and another Mac mail app add
        /// nothing), so nothing is drawn, and a forged CANCEL has no line to forge (founder, 2026-11-06).
        case replyOrCancel
        /// Google's own copy says the event is cancelled (an invitation email for an event since cancelled).
        case cancelled
        case loading
        case notGuest
        /// Calendar is switched off or not granted for the account: the feature is off, nothing is drawn.
        case calendarOff
        case notOnCalendar
        /// The found event's organizer is not the file's: a forged email reusing a real UID. No buttons.
        case mismatch
        case answerable(current: InviteAnswer?, sending: InviteAnswer?, error: String?)
        case offline
        /// The lookup failed for a reason other than being offline. Fails closed: no buttons, Try Again.
        case lookupFailed
    }

    struct Confirmed: Equatable {
        let summary: String?; let start: String?; let end: String?; let location: String?
        /// Google's SEQUENCE.
        let sequence: Int?
        /// Google's guests, names cleaned.
        let guests: [InviteGuest]
        /// Google's Meet address, only when it is an https meet.google.com one (`InvitationBannerModel.meetURL`).
        let meetLink: URL?
        /// "Weekly on Monday, 4 times", from Google's RRULE (`RecurrenceText`).
        let repeats: String?
        init(summary: String?, start: String?, end: String? = nil, location: String? = nil, sequence: Int? = nil,
             guests: [InviteGuest] = [], meetLink: URL? = nil, repeats: String? = nil) {
            self.summary = summary; self.start = start; self.end = end; self.location = location
            self.sequence = sequence; self.guests = guests; self.meetLink = meetLink; self.repeats = repeats
        }
    }

    /// Only an https address on meet.google.com, with no user, password or port, becomes the Join button:
    /// the field is Google's, but a button that opens a URL must never open anything else.
    static func meetURL(_ s: String?) -> URL? {
        guard let s, let c = URLComponents(string: s), c.scheme?.lowercased() == "https",
              c.host?.lowercased() == "meet.google.com", c.user == nil, c.password == nil, c.port == nil,
              let url = c.url else { return nil }
        return url
    }

    private(set) var state: State = .checking

    /// Whether the banner draws anything in `state` (founder, 2026-11-06: no banner for a reply or with
    /// Calendar off).
    static func isDrawn(_ state: State) -> Bool {
        switch state {
        case .checking, .replyOrCancel, .calendarOff: false
        default: true
        }
    }
    let invite: CalendarInvite
    private(set) var isUpdated = false
    /// "Updated" as drawn: the stored-message comparison uses the file's SEQUENCE, which a forged email can
    /// set, so beside Google's details it also needs Google's own sequence to agree.
    var showsUpdated: Bool {
        guard isUpdated else { return false }
        guard let confirmed else { return true }
        return confirmed.sequence == invite.sequence
    }
    /// Google's title and start for the event, set when the lookup found it and the state is answerable (nil
    /// otherwise). When non-nil the view shows THESE in place of the file's title and time, because a past
    /// guest knows the UID and organizer and could forge the rest. Google's summary, or a neutral "Invitation"
    /// when it is nil, NEVER the file's summary; likewise Google's start, or no time line.
    private(set) var confirmed: Confirmed?
    /// Google's guests as drawn. Your own row takes its answer from `state`, the one owner of it, so it moves
    /// with the buttons; the lookup's copy of it goes stale the moment an answer is sent.
    var guests: [InviteGuest] {
        let all = confirmed?.guests ?? []
        guard case let .answerable(current, _, _) = state else { return all }
        return all.map { g in
            g.isYou ? InviteGuest(email: g.email, name: g.name, answer: current, isOrganizer: g.isOrganizer, isYou: true) : g
        }
    }

    private let accountId: String
    private let messageId: String
    private let store: MailStore
    private let calendar: (any CalendarAnswering)?
    private var guestEmail = ""

    init(invite: CalendarInvite, accountId: String, messageId: String, store: MailStore,
         calendar: (any CalendarAnswering)?) {
        self.invite = invite; self.accountId = accountId; self.messageId = messageId
        self.store = store; self.calendar = calendar
    }

    func appear() async {
        if case .answerable(_, .some, _) = state { return }   // an answer is in flight
        // A drawn banner shows loading at once (Google's details and the buttons go together); one not
        // yet drawn stays hidden until it is known to be drawn.
        state = Self.isDrawn(state) ? .loading : .checking
        confirmed = nil
        if invite.method != .request { state = .replyOrCancel; return }
        guard let calendar, await calendar.isUsable(accountId: accountId) else { state = .calendarOff; return }
        state = .loading
        isUpdated = await Self.updated(invite, accountId: accountId, messageId: messageId, store: store)
        await resolveRequest(calendar)
    }

    /// The view's Try Again after `.lookupFailed` or `.offline`.
    func retry() async { await appear() }

    func answer(_ a: InviteAnswer) async {
        guard let calendar, case let .answerable(current, nil, _) = state, confirmed != nil else { return }
        state = .answerable(current: current, sending: a, error: nil)
        do {
            try await calendar.answer(accountId: accountId, invite: invite, email: guestEmail, a)
            state = .answerable(current: a, sending: nil, error: nil)
        } catch {
            let text = Self.isOffline(error) ? "Needs a connection. Try again." : "Couldn't send your answer. Try again."
            state = .answerable(current: current, sending: nil, error: text)
        }
    }

    private func resolveRequest(_ calendar: any CalendarAnswering) async {
        // No organizer in the file: nothing Google holds can be checked against it.
        guard invite.organizer != nil else { state = .mismatch; return }
        var email = ""
        if let addresses = await calendar.addresses(accountId: accountId) {
            guard let me = invite.attendee(matching: addresses) else { state = .notGuest; return }
            email = me.email
        }
        guestEmail = email
        do {
            switch try await calendar.currentAnswer(accountId: accountId, invite: invite, email: email) {
            case .notOnCalendar:
                state = .notOnCalendar
            case let .found(answer, refusal, summary, start, end, location, sequence, guests, meetLink,
                            recurrence, isOccurrence):
                switch refusal {
                case .organizerMismatch: state = .mismatch
                case .cancelled: state = .cancelled
                case .noSelfAttendee: state = .notGuest
                case nil:
                    // Google's text is organizer-authored (or an attacker's, when Google auto-added an event
                    // from their mail): the same cleaning and cap as the file's.
                    let cleanGuests = guests.map {
                        InviteGuest(email: ICSParser.clean($0.email), name: $0.name.map(ICSParser.clean),
                                    answer: $0.answer, isOrganizer: $0.isOrganizer, isYou: $0.isYou)
                    }
                    confirmed = Confirmed(summary: summary.map(ICSParser.clean), start: start, end: end,
                                          location: location.map(ICSParser.clean), sequence: sequence,
                                          guests: cleanGuests, meetLink: Self.meetURL(meetLink),
                                          repeats: RecurrenceText.describe(recurrence, isOccurrence: isOccurrence,
                                                                           startWeekday: InvitationBanner.weekday(ofGoogleStart: start)))
                    state = .answerable(current: answer, sending: nil, error: nil)
                }
            }
        } catch {
            state = Self.isOffline(error) ? .offline : .lookupFailed
        }
    }

    private static func isOffline(_ error: Error) -> Bool {
        guard let e = error as? URLError else { return false }
        return [.notConnectedToInternet, .networkConnectionLost, .timedOut].contains(e.code)
    }

    /// Another stored message of this UID with a lower SEQUENCE than this invite's.
    private static func updated(_ invite: CalendarInvite, accountId: String, messageId: String,
                                store: MailStore) async -> Bool {
        guard let all = try? await store.inviteSequences(accountId: accountId, uid: invite.uid) else { return false }
        return all.contains { $0.messageId != messageId && $0.sequence < invite.sequence }
    }
}
