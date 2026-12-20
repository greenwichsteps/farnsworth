import Foundation
import GmailAPI

/// Synchronous server-side filter management (list/create/delete/edit). Not queued and not
/// cached locally: filters are a rarely-viewed settings surface, fetched on demand. Gmail has
/// no filter-update endpoint, so `edit` is create-new-then-delete-old.
public struct FilterManager: Sendable {
    private let api: any GmailAPIClient
    public init(api: any GmailAPIClient) { self.api = api }

    public func list() async throws -> [MailFilter] {
        try await api.listFilters().map(MailFilter.init(wire:))
    }

    @discardableResult
    public func create(_ filter: MailFilter) async throws -> MailFilter {
        MailFilter(wire: try await api.createFilter(filter.wire))
    }

    public func delete(filterID: String) async throws {
        try await api.deleteFilter(id: filterID)
    }

    /// A filter carrying an action Gmail's API does not model, which this app therefore cannot
    /// rebuild. Editing such a filter would delete the action along with the filter.
    public struct UnreproducibleFilter: Error, LocalizedError {
        public let actions: [String]
        public var errorDescription: String? {
            "This filter does something Farnsworth cannot recreate"
                + (actions.isEmpty ? "" : " (\(actions.joined(separator: ", ")))")
                + ". Editing it here would remove that, so it has to be edited in Gmail."
        }
    }

    /// Non-atomic: create the replacement first, then delete the old id. If the delete fails, the
    /// failure mode is a visible duplicate (recoverable) rather than data loss.
    ///
    /// **Refuses outright when the filter does something we could not decode.** There is no update
    /// endpoint, so an edit is a rebuild from what we understood — and Gmail's web UI offers filter
    /// actions its API does not expose, "Send template" among them
    /// (`evidence/2026-09-23-gmail-templates.md`). Rebuilding such a filter would silently drop the
    /// part we never saw, and the user would discover it when their auto-responder stopped.
    ///
    /// Refusing is the right failure here precisely because it is visible. The alternative is an
    /// edit that appears to succeed and quietly removes something from a live account.
    @discardableResult
    public func edit(filterID: String, to newFilter: MailFilter, original: MailFilter? = nil) async throws -> MailFilter {
        let unreproducible = original?.action.unreproducible ?? newFilter.action.unreproducible
        guard unreproducible.isEmpty else { throw UnreproducibleFilter(actions: unreproducible) }
        let created = try await create(newFilter)
        try await api.deleteFilter(id: filterID)
        return created
    }
}
