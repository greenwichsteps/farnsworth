import Foundation
import Observation

/// What a new message starts out holding beyond its To line: a `mailto:` link's Cc, Bcc, subject
/// and body (founder, 2026-09-29, parity with other Mac mail apps). Empty for every other New Message.
public struct ComposeSeed: Sendable, Equatable {
    public var cc = ""
    public var bcc = ""
    public var subject = ""
    public var body = ""
    public init(cc: String = "", bcc: String = "", subject: String = "", body: String = "") {
        self.cc = cc; self.bcc = bcc; self.subject = subject; self.body = body
    }
}

/// A `mailto:` link (RFC 6068), as a web page or another app hands it to the default mail app.
///
/// A link can only ever OPEN a message for the user to read and send: nothing here sends, and every
/// header but To, Cc, Bcc, Subject and Body (In-Reply-To, attachments, anything else) is ignored,
/// as Apple Mail ignores them.
public struct MailtoLink: Sendable, Equatable {
    public let to: String
    public let seed: ComposeSeed

    public init(to: String, seed: ComposeSeed = ComposeSeed()) { self.to = to; self.seed = seed }

    /// Nil for anything that is not a `mailto:` URL.
    public init?(_ url: URL) {
        guard url.scheme?.lowercased() == "mailto",
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        // RFC 6068: the addresses in the path, comma-separated and percent-encoded, plus any `to=`.
        // `+` is a literal plus here (it is not a form encoding), which `URLComponents` already keeps.
        var to = [parts.path].filter { !$0.isEmpty }
        var cc: [String] = [], bcc: [String] = []
        var subject = "", body = ""
        for item in parts.queryItems ?? [] {
            let value = item.value ?? ""
            switch item.name.lowercased() {
            case "to": to.append(value)
            case "cc": cc.append(value)
            case "bcc": bcc.append(value)
            case "subject": subject = value
            case "body": body = value
            default: break
            }
        }
        func line(_ s: String) -> String {
            // A header is one line: a CR or LF smuggled into To or Subject would reach the message's
            // headers as something else entirely.
            s.components(separatedBy: .newlines).joined(separator: " ").trimmingCharacters(in: .whitespaces)
        }
        func list(_ parts: [String]) -> String {
            parts.map(line).filter { !$0.isEmpty }.joined(separator: ", ")
        }
        self.to = list(to)
        self.seed = ComposeSeed(cc: list(cc), bcc: list(bcc), subject: line(subject),
                                // RFC 6068 spells line breaks %0D%0A; the editor wants plain newlines.
                                body: body.replacingOccurrences(of: "\r\n", with: "\n"))
    }
}

/// Links that arrived before the mailbox could open a message for them: at launch by a link, or while
/// signed out. The app delegate adds; the mailbox window opens each one as a New Message once it has
/// an account to send from, and until then they wait here rather than being dropped.
@MainActor
@Observable
public final class MailtoInbox {
    public private(set) var pending: [MailtoLink] = []

    public init() {}

    /// False, and nothing kept, for anything that is not a `mailto:` link.
    /// The most links held at once (security review, 2026-10-02): a burst cannot open an unbounded
    /// number of compose windows.
    public static let limit = 10

    @discardableResult
    public func receive(_ url: URL) -> Bool {
        guard let link = MailtoLink(url), pending.count < Self.limit else { return false }
        pending.append(link)
        return true
    }

    /// Every waiting link as the New Message it opens, sending from `account`, and the inbox emptied.
    /// With no account to send from (signed out, or accounts not loaded yet) nothing is taken: the
    /// links wait for the next call rather than opening a message that could never be sent.
    public func takeIntents(sendingFrom account: String?) -> [ComposeModel.Intent] {
        guard let account, !pending.isEmpty else { return [] }
        defer { pending = [] }
        return pending.map { .new(to: $0.to, accountId: account, seed: $0.seed) }
    }
}
