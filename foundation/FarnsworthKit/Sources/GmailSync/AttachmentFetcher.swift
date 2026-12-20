import Foundation
import GmailAPI
import MailStore
import Compose   // Data(base64URLEncoded:)

/// Fetch one received attachment's bytes on demand via `messages.attachments.get`.
///
/// The store keeps attachment *metadata* (id = Gmail `attachmentId`, filename, mimeType, size);
/// the bytes themselves are large and fetched lazily here, never persisted by this type.
/// A-001-clean: this reads server state, holds nothing locally.
public struct AttachmentFetcher: Sendable {
    private let api: any GmailAPIClient
    public init(api: any GmailAPIClient) { self.api = api }

    public enum FetchError: Error, Sendable {
        case noData            // the attachment part carried no `data` (or it failed to base64url-decode)
    }

    /// Decoded bytes for a stored attachment.
    /// - Throws `FetchError.noData` if the part has no decodable data, or the underlying API error on failure.
    /// - Note: inline attachments (id prefixed `inline-`, no real `attachmentId`) are not served here yet;
    ///   their bytes live inline in the message part, not behind `attachments.get`. Deferred follow-up.
    public func fetch(_ attachment: Attachment) async throws -> Data {
        let body = try await api.getAttachment(messageId: attachment.messageId, attachmentId: attachment.id)
        guard let raw = body.data, let bytes = Data(base64URLEncoded: raw) else { throw FetchError.noData }
        return bytes
    }
}
