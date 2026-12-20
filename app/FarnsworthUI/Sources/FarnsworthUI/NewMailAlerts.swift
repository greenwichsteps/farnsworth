import Foundation
import MailStore

/// Turning new mail into what a notification says (GRE-385).
///
/// Pure, so the wording is testable without a notification centre. The app target formats nothing.
enum NewMailAlerts {
    /// macOS collapses a burst into a stack, but a hundred at once is still a hundred. A sync that
    /// brings in more than this says so in one line instead, which is what Mail does on returning
    /// from a long offline stretch.
    static let individualLimit = 5

    /// `allInInbox` is false when any account notifies about All Mail, whose arrivals may be filtered
    /// out of the Inbox or sit in a category tab: the summary must not then say "in your Inbox".
    static func build(_ messages: [MessageSummary], allInInbox: Bool = true, now: Date = Date()) -> [NewMailAlert] {
        guard !messages.isEmpty else { return [] }
        if messages.count > individualLimit {
            // Opens the newest of them, because a summary with nothing to click is a dead end.
            // `messageSummaries` is newest first.
            return [NewMailAlert(accountId: messages[0].accountId, messageID: messages[0].id,
                                 title: "\(messages.count) new messages",
                                 body: allInInbox ? "in your Inbox" : "in your mail",
                                 messageCount: messages.count)]
        }
        return messages.map { m in
            let code = LoginCode.detect(
                context: LoginCode.Context(subject: m.subject ?? "", snippet: HTMLEntities.decode(m.snippet ?? ""),
                                           senderAddress: DisplayName.address(m.sender ?? ""),
                                           receivedAt: m.date ?? .distantPast, labels: m.labelIds),
                text: "", links: [], now: now)?.code
            return NewMailAlert(accountId: m.accountId, messageID: m.id,
                                title: sender(m),
                                body: subtitle(m),
                                code: code, receivedAt: code == nil ? nil : m.date)
        }
    }

    /// `DisplayName.from` falls back to the address, and to an empty string for an empty header, so
    /// this is the only place that has to have an answer for a message with no sender at all.
    private static func sender(_ m: MessageSummary) -> String {
        let name = DisplayName.from(m.sender ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? "Unknown sender" : name
    }

    /// Subject then snippet, which is the order a mail notification reads in. A message with neither
    /// still has to say something, or the banner is a blank rectangle with a name on it.
    private static func subtitle(_ m: MessageSummary) -> String {
        let subject = m.subject?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let snippet = HTMLEntities.decode(m.snippet ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if subject.isEmpty && snippet.isEmpty { return "(no subject)" }
        if subject.isEmpty { return snippet }
        if snippet.isEmpty { return subject }
        return "\(subject)\n\(snippet)"
    }
}
