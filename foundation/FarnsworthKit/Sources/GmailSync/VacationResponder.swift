import GmailAPI

/// Synchronous vacation auto-responder management (get/update). Not queued and not cached locally:
/// a rarely-touched settings surface, fetched on demand (mirrors FilterManager). Gmail exposes only
/// get + update (a full PUT), so `update` replaces the whole resource — read-modify-write from `get`.
public struct VacationResponder: Sendable {
    private let api: any GmailAPIClient
    public init(api: any GmailAPIClient) { self.api = api }

    public func get() async throws -> VacationSettings {
        VacationSettings(wire: try await api.getVacation())
    }

    @discardableResult
    public func update(_ settings: VacationSettings) async throws -> VacationSettings {
        VacationSettings(wire: try await api.updateVacation(settings.wire))
    }
}
