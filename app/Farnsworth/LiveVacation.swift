import FarnsworthUI
import GmailAPI
import GmailSync

/// The app's live implementation of FarnsworthUI's `VacationResponding`, over the foundation
/// `VacationResponder` (GRE-207). Two plain value types, mapped case by case, because `FarnsworthUI`
/// links only the MailStore product and cannot see `VacationSettings`.
///
/// It rides the SAME silent-token api as sync, flush and compose, so reading or writing the responder
/// can never pop a consent window (GRE-181's gate).
struct LiveVacation: VacationResponding {
    let auth: AccountAuth

    /// One responder per call, for the account the call names, the same shape as `LiveFilters`. It
    /// used to be one `VacationResponder` over the first account's api, so every other mailbox's
    /// responder was unreachable and Settings > Vacation silently edited the first one's.
    private func responder(_ accountId: String) async -> VacationResponder {
        let oauth = await auth.oauth(for: accountId)
        return VacationResponder(api: LiveGmailAPI(tokenProvider: SilentTokenProvider(oauth: oauth), account: accountId))
    }

    func get(accountId: String) async throws -> VacationAutoReply {
        Self.ui(try await responder(accountId).get())
    }

    @discardableResult
    func update(_ reply: VacationAutoReply, accountId: String) async throws -> VacationAutoReply {
        Self.ui(try await responder(accountId).update(Self.wire(reply)))
    }

    /// Gmail leaves the text fields absent rather than empty, and the form needs strings.
    private static func ui(_ s: VacationSettings) -> VacationAutoReply {
        VacationAutoReply(enabled: s.enabled,
                          subject: s.subject ?? "",
                          body: s.bodyPlainText ?? "",
                          restrictToContacts: s.restrictToContacts,
                          restrictToDomain: s.restrictToDomain,
                          start: s.start, end: s.end,
                          bodyHTML: s.bodyHtml)
    }

    /// Back the other way, empty becomes absent: `updateVacation` is a full PUT, so sending `""` would
    /// store an empty subject where the user meant to have none.
    private static func wire(_ r: VacationAutoReply) -> VacationSettings {
        VacationSettings(enabled: r.enabled,
                         subject: r.subject.isEmpty ? nil : r.subject,
                         bodyPlainText: r.body.isEmpty ? nil : r.body,
                         bodyHtml: r.bodyHTML,
                         restrictToContacts: r.restrictToContacts,
                         restrictToDomain: r.restrictToDomain,
                         start: r.start, end: r.end)
    }
}
