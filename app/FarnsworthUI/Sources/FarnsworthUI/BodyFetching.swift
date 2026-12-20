import SwiftUI

/// Seam for fetching a message's full body on demand and caching it in the store. The app injects a
/// live implementation wrapping the foundation `BodyFetcher` over the Gmail API; `FarnsworthUI` stays
/// `MailStore`-only and never imports GmailSync (same pattern as `MutationFlushing`/`MailComposing`).
///
/// GRE-377: the app never fetched bodies (`BodyFetcher` was wired only into the CLI), so the reading
/// pane and draft prefill read an always-empty `message_body` and rendered blank. The coordinator/
/// compose now call this on open. Best-effort + non-throwing: on failure the store keeps what it had.
///
/// `accountId` is the CALLER's to supply (GRE-205, Task 6): the coordinator has it from `MailTarget`,
/// and the reading pane has it on every `ReadingMessage` it holds, so neither needs the live
/// implementation to look up which account owns a bare message id.
public protocol BodyFetching: Sendable {
    func fetchBody(messageID: String, accountId: String) async
}

/// No-op default for tests and previews.
public struct NoBodyFetch: BodyFetching {
    public init() {}
    public func fetchBody(messageID: String, accountId: String) async {}
}

private struct BodyFetchingKey: EnvironmentKey {
    static let defaultValue: any BodyFetching = NoBodyFetch()
}

public extension EnvironmentValues {
    /// Injected from the app target (mirrors `\.composing`/`\.outbox`): `FarnsworthApp` builds
    /// `LiveBodyFetch` over the foundation `BodyFetcher` so `RootView` can build a `ComposeModel`
    /// that fetches a draft's body without `FarnsworthUI` importing GmailSync.
    var bodyFetch: any BodyFetching {
        get { self[BodyFetchingKey.self] }
        set { self[BodyFetchingKey.self] = newValue }
    }
}
