import GmailAPI

/// The three headers a reply needs that `Message` did not keep (app/reply-headers-design.md), read
/// from a message's header list. Absent is `""`, never nil: nil in the store means never captured.
///
/// Nil for a response with NO headers at all (review, 2026-09-30): that is "not captured", and
/// recording it as "captured, all absent" would switch off the Gmail fallback for that message.
public struct ReplyHeaders: Sendable, Equatable {
    public let messageId: String
    public let references: String
    public let replyTo: String

    public init?(headers: [GmailMessageMeta.Header]) {
        guard !headers.isEmpty else { return nil }
        func value(_ name: String) -> String {
            headers.first { $0.name.lowercased() == name }?.value ?? ""
        }
        messageId = value("message-id"); references = value("references"); replyTo = value("reply-to")
    }
}
