import FarnsworthUI
import Foundation
import GmailAPI
import MailStore

/// GRE-382: the invitation banner's Google Calendar calls, for the message's own account.
/// A thin adapter: the decisions (self attendee, organizer match, cancelled) live on `CalendarEvent` and are tested there.
struct LiveCalendarAnswering: CalendarAnswering {
    let store: MailStore
    let auth: AccountAuth
    let sendAs: CachedSendAs?
    /// Live check C3: "all" mails the organiser exactly once; "none" sends nothing.
    static let sendUpdates = "all"

    func isUsable(accountId: String) async -> Bool {
        guard let account = try? await store.account(id: accountId) else { return false }
        return AccountServices.isUsable(.calendar, account: account)
    }

    func addresses(accountId: String) async -> [String]? {
        let own = (try? await store.account(id: accountId))?.email.map { [$0] } ?? []
        guard let sendAs else { return own }
        // A send-as failure is nil, not "no aliases": the model then lets Google's self attendee decide.
        guard let aliases = try? await sendAs.addresses(accountId: accountId) else { return nil }
        return own + aliases.map(\.email)
    }

    private func client(_ accountId: String) async -> LiveCalendarAPI {
        LiveCalendarAPI(tokenProvider: SilentTokenProvider(oauth: await auth.oauth(for: accountId)))
    }

    func currentAnswer(accountId: String, invite: CalendarInvite, email: String) async throws -> InviteLookup {
        do {
            guard let event = try await client(accountId).event(iCalUID: invite.uid, recurrenceId: invite.recurrenceId)
            else { return .notOnCalendar }
            // The same predicate the write applies: buttons are offered only where a write can succeed.
            let refusal: InviteLookup.Refusal? = switch event.answerRefusal(forOrganizer: invite.organizer?.email) {
            case .organizerMismatch: .organizerMismatch
            case .cancelled: .cancelled
            case .noSelfAttendee: .noSelfAttendee
            case nil: nil
            }
            let guests = event.attendees.map {
                InviteGuest(email: $0.email, name: $0.name, answer: InviteAnswer(googleStatus: $0.responseStatus),
                            isOrganizer: $0.isOrganizer, isYou: $0.isSelf)
            }
            return .found(answer: event.selfAttendee.flatMap { InviteAnswer(googleStatus: $0.responseStatus) },
                          refusal: refusal, summary: event.summary, start: event.start, end: event.end,
                          location: event.location, sequence: event.sequence, guests: guests,
                          meetLink: event.meetLink, recurrence: event.recurrence, isOccurrence: event.isOccurrence)
        } catch {
            Self.logFailure("read", error)
            throw error
        }
    }

    func answer(accountId: String, invite: CalendarInvite, email: String, _ a: InviteAnswer) async throws {
        do {
            guard let wire = CalendarAnswer(rawValue: a.googleStatus) else { return }
            try await client(accountId).answerInvitation(
                iCalUID: invite.uid, recurrenceId: invite.recurrenceId, organizer: invite.organizer?.email,
                answer: wire, sendUpdates: Self.sendUpdates)
        } catch {
            Self.logFailure("answer", error)
            throw error
        }
    }

    /// The HTTP status or the error's type name, never `CalendarError.http`'s body (it can quote what was sent).
    private static func logFailure(_ what: String, _ error: Error) {
        let reason: String
        if case CalendarError.http(let status, _) = error {
            reason = "HTTP \(status)"
        } else if let refused = error as? CalendarAnswerRefused {
            reason = "refused: \(refused.reason.rawValue)"
        } else {
            reason = String(describing: type(of: error))
        }
        LiveSync.log.error("calendar \(what, privacy: .public) failed: \(reason, privacy: .public)")
    }
}
