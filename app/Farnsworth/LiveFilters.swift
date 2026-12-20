import FarnsworthUI
import GmailAPI
import GmailSync

/// The app's live implementation of FarnsworthUI's `FilterManaging`, over the foundation
/// `FilterManager` (GRE-203). Two value types mapped field by field, because `FarnsworthUI` links
/// only the MailStore product and cannot see `MailFilter`.
///
/// Rides the SAME silent-token api as everything else, so managing filters can never pop a consent
/// window (GRE-181's gate).
struct LiveFilters: FilterManaging {
    let auth: AccountAuth

    /// One manager per call, for the account the call names (GRE-511). `FilterManager` stores nothing
    /// locally, so unlike `LiveLabels` this needs no store, only that account's credentials.
    private func manager(_ accountId: String) async -> FilterManager {
        let oauth = await auth.oauth(for: accountId)
        let api = LiveGmailAPI(tokenProvider: SilentTokenProvider(oauth: oauth), account: accountId)
        return FilterManager(api: api)
    }

    func list(accountId: String) async throws -> [MailFilterSpec] {
        try await manager(accountId).list().map { Self.ui($0, accountId: accountId) }
    }

    func create(_ filter: MailFilterSpec, accountId: String) async throws {
        try await manager(accountId).create(Self.wire(filter))
    }

    func edit(id: String, accountId: String, to filter: MailFilterSpec) async throws {
        try await manager(accountId).edit(filterID: id, to: Self.wire(filter))
    }

    func delete(id: String, accountId: String) async throws {
        try await manager(accountId).delete(filterID: id)
    }

    /// Gmail leaves absent criteria nil rather than empty, and the form needs strings. `accountId` is
    /// the account this filter was LISTED from (GRE-511), so an edit or delete made after the Settings
    /// picker moves elsewhere still goes back to it.
    private static func ui(_ f: MailFilter, accountId: String) -> MailFilterSpec {
        MailFilterSpec(accountId: accountId, id: f.id,
                       from: f.criteria.from ?? "",
                       to: f.criteria.to ?? "",
                       subject: f.criteria.subject ?? "",
                       hasWords: f.criteria.query ?? "",
                       doesNotHave: f.criteria.negatedQuery ?? "",
                       hasAttachment: f.criteria.hasAttachment ?? false,
                       addLabelIds: f.action.addLabelIds,
                       removeLabelIds: f.action.removeLabelIds,
                       forward: f.action.forward,
                       excludeChats: f.criteria.excludeChats,
                       size: f.criteria.size,
                       sizeComparison: f.criteria.sizeComparison,
                       // GRE-577: carried so a filter that does more than the API shows is never
                       // read as a block, and so `FilterManager.edit` can refuse to rebuild it.
                       unreproducible: f.action.unreproducible)
    }

    /// Back the other way, turning empty strings into absent fields — Gmail treats `""` as a criterion
    /// that matches nothing rather than as an omitted one.
    ///
    /// `forward`, `size`, `excludeChats` and `sizeComparison` are carried straight through: the pane
    /// cannot edit them, and dropping them here would silently rewrite a filter made in Gmail web.
    private static func wire(_ s: MailFilterSpec) -> MailFilter {
        func text(_ v: String) -> String? {
            let t = v.trimmingCharacters(in: .whitespacesAndNewlines)
            return t.isEmpty ? nil : t
        }
        return MailFilter(
            id: s.id,
            criteria: MailFilter.Criteria(from: text(s.from), to: text(s.to), subject: text(s.subject),
                                          query: text(s.hasWords), negatedQuery: text(s.doesNotHave),
                                          hasAttachment: s.hasAttachment ? true : nil,
                                          excludeChats: s.excludeChats,
                                          size: s.size, sizeComparison: s.sizeComparison),
            action: MailFilter.Action(addLabelIds: s.addLabelIds, removeLabelIds: s.removeLabelIds,
                                      forward: s.forward, unreproducible: s.unreproducible))
    }
}
