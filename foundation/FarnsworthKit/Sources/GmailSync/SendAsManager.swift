import GmailAPI

/// Synchronous read of the user's send-as / From addresses (with signatures). Not queued and not
/// cached locally: a rarely-touched settings surface, fetched on demand (mirrors FilterManager /
/// VacationResponder). Read-only — editing signatures/aliases (users.settings.sendAs update/create)
/// is the write half, deferred with the compose "From" picker + signature-on-send integration.
public struct SendAsManager: Sendable {
    private let api: any GmailAPIClient
    public init(api: any GmailAPIClient) { self.api = api }

    public func list() async throws -> [SendAsAddress] {
        try await api.listSendAs().map(SendAsAddress.init(wire:))
    }
}
