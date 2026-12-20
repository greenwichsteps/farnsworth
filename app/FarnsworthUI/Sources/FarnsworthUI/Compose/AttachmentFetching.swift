import SwiftUI

/// Seam for fetching one received attachment's bytes on demand. The app injects a live implementation
/// wrapping the foundation `AttachmentFetcher` over the Gmail API; `FarnsworthUI` stays `MailStore`-only
/// and never imports GmailSync (same pattern as `BodyFetching`/`MailComposing`/`Outboxing`).
///
/// GRE-292: forwarding re-attaches the original message's files, whose bytes are not stored locally
/// (the `Attachment` table holds only metadata). `ComposeModel.prefill(.forward)` calls this per stored
/// attachment. Best-effort + non-throwing: an attachment the seam can't serve (inline, or a fetch
/// failure) returns nil and is skipped rather than attached as an empty file.
///
/// `accountId` is the CALLER's to supply (GRE-205, Task 6), exactly like `BodyFetching`: the received
/// attachment strip has it on the owning `ReadingMessage`, and `ComposeModel`'s forward re-attach passes
/// the forwarded message's own `accountId` (a READ of a message whose owner is already known).
public protocol AttachmentFetching: Sendable {
    func fetchAttachment(messageID: String, accountId: String, attachmentID: String) async -> Data?
}

/// No-op default for tests and previews.
public struct NoAttachmentFetch: AttachmentFetching {
    public init() {}
    public func fetchAttachment(messageID: String, accountId: String, attachmentID: String) async -> Data? { nil }
}

private struct AttachmentFetchingKey: EnvironmentKey {
    static let defaultValue: any AttachmentFetching = NoAttachmentFetch()
}

public extension EnvironmentValues {
    /// Injected from the app target (mirrors `\.bodyFetch`): `FarnsworthApp` builds `LiveAttachmentFetch`
    /// over the foundation `AttachmentFetcher` so a forward compose can re-attach the original's files.
    var attachmentFetch: any AttachmentFetching {
        get { self[AttachmentFetchingKey.self] }
        set { self[AttachmentFetchingKey.self] = newValue }
    }
}
