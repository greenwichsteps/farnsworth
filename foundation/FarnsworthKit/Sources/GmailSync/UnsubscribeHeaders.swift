import GmailAPI

/// The sender's List-Unsubscribe (RFC 2369) and List-Unsubscribe-Post (RFC 8058) headers, read from a
/// message's header list (GRE-574, app/gre-574-unsubscribe-design.md). Absent is `""`, never nil: nil
/// in the store means never captured.
///
/// Nil for a response with NO headers at all, as `ReplyHeaders` is: that is "not captured".
public struct UnsubscribeHeaders: Sendable, Equatable {
    public let listUnsubscribe: String
    public let post: String

    public init?(headers: [GmailMessageMeta.Header]) {
        guard !headers.isEmpty else { return nil }
        func value(_ name: String) -> String {
            headers.first { $0.name.lowercased() == name }?.value ?? ""
        }
        listUnsubscribe = value("list-unsubscribe"); post = value("list-unsubscribe-post")
    }
}
