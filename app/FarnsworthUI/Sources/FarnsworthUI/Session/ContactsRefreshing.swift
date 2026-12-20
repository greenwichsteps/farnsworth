import Foundation

/// One refresh of one account's Google contacts into the store (GRE-381). `FarnsworthUI` links
/// MailStore only, so `ContactsSync` lives behind this seam, exactly as `Backfilling` keeps the
/// engine out. A source that fails is the implementation's to record; a throw is for a failure of
/// the whole refresh (the store, cancellation, or every source failing), which `ContactsLoop`
/// retries after 15 minutes without reloading the photos.
public protocol ContactsRefreshing: Sendable {
    func refresh(accountId: String) async throws
}

/// For tests and previews: refreshes nothing.
public struct NoContactsRefresh: ContactsRefreshing {
    public init() {}
    public func refresh(accountId: String) async throws {}
}
