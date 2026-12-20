import Foundation

/// The Unsubscribe alert on the open conversation (GRE-574, app/gre-574-unsubscribe-design.md): the
/// confirmation, then the archive question, or a failure. Held by the coordinator, so it joins
/// `isModalPresented`, and carried whole into each button's action, so a dismissal that clears the
/// coordinator's copy first (the GRE-469 lesson) cannot turn a confirmation into a no-op.
public struct UnsubscribeDialog: Equatable, Sendable {
    public enum Stage: Equatable, Sendable {
        /// "Unsubscribe from <sender>?", by this method.
        case confirm(UnsubscribeOffer.Method)
        /// Done by this method; Archive or Keep.
        case archive(UnsubscribeOffer.Method)
        /// The one-click POST failed; the alert may offer `fallback`.
        case failed(reason: String, fallback: UnsubscribeOffer.Method?)
    }

    public let messageID: String
    public let accountID: String
    /// Shown in the email method's confirmation: which of your addresses the email leaves from.
    public let accountEmail: String?
    /// The sender as the header shows it: the display name, else the address.
    public let sender: String
    public let offer: UnsubscribeOffer
    /// What the pane showed when the user asked (review I1): a follow-up alert is offered only while
    /// the pane still shows it.
    public let paneTarget: MailTarget?
    /// What Archive archives: what the pane shows (the conversation, or the one message with threading
    /// off). Nil when it is not in the Inbox, and then nobody is asked.
    public let archiveTarget: MailTarget?
    public var stage: Stage
    /// The From header the email goes out with: the alias the list mail came to, or nil for the
    /// account's own address (founder, 2026-11-11, Gmail's rule). `accountEmail` names the same address.
    public var fromHeader: String? = nil

    public var title: String {
        let sender = Self.shownSender(self.sender)
        switch stage {
        case .confirm: return "Unsubscribe from \(sender)?"
        case .archive(let method): return Self.doneLine(method, sender: sender)
        case .failed: return "Couldn't unsubscribe from \(sender)."
        }
    }

    /// The longest sender name shown; a longer one is cut with an ellipsis.
    static let maxSenderShown = 60

    /// The sender's display name as these lines show it (security review M1, 2026-11-11): the sender
    /// chooses it, so without this a name with a line break drew a fake "To:" line above the real one.
    /// Control, format and bidi characters removed (`shownSafely`), runs of spaces collapsed, length capped.
    static func shownSender(_ raw: String) -> String {
        let clean = UnsubscribeOffer.shownSafely(raw)
            .split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        return clean.count > maxSenderShown ? String(clean.prefix(maxSenderShown)) + "…" : clean
    }

    public var message: String {
        switch stage {
        case .confirm(let method):
            switch method {
            case .oneClick(let url):
                return "Farnsworth will ask \(ShownHost.of(url) ?? "the sender") to remove you from this list."
            case .email(let email):
                // Review M3 and its re-review: the recipient and the subject exactly as they will be
                // sent, each on its OWN line, recipient first, so a sender-chosen subject cannot pose as
                // part of the sentence or as the address (it is also stripped of format characters).
                let from = accountEmail.map { " from \($0)" } ?? ""
                // And the body (GRE-590): the list chooses it, so the user sees every word sent.
                return "Farnsworth will send this email\(from):\nTo: \(email.to)\nSubject: \(email.subject)\nText: \(email.body)"
            case .web(let url):
                return "The unsubscribe page at \(ShownHost.of(url) ?? "the sender") will open in your browser."
            }
        case .archive:
            if case .message = archiveTarget { return "Archive this message?" }
            return "Archive this conversation?"
        case .failed(let reason, _):
            return reason
        }
    }

    /// One button of the alert (review M8). The FIRST is the default: `UnsubscribeAlert` adds them in
    /// this order to an `NSAlert`, whose first button takes Return.
    public struct Choice: Equatable, Sendable {
        public enum Action: Equatable, Sendable { case unsubscribe(UnsubscribeOffer.Method), archive, dismiss }
        public let title: String
        public let action: Action
        public let isCancel: Bool
        public let isDefault: Bool
    }

    /// The buttons for this stage. Wherever a button would send something out of the Mac (a POST, an
    /// email, the browser), CANCEL is first: AppKit gives it Escape, Return presses nothing, and the outward action
    /// needs a click (review M8, consistent with GRE-575). Archive is local and undoable, so it may be
    /// the default.
    public var choices: [Choice] {
        switch stage {
        case .confirm(let method):
            return [Choice(title: "Cancel", action: .dismiss, isCancel: true, isDefault: true),
                    Choice(title: "Unsubscribe", action: .unsubscribe(method), isCancel: false, isDefault: false)]
        case .archive:
            return [Choice(title: "Archive", action: .archive, isCancel: false, isDefault: true),
                    Choice(title: "Keep", action: .dismiss, isCancel: true, isDefault: false)]
        case .failed(_, let fallback?):
            return [Choice(title: "Cancel", action: .dismiss, isCancel: true, isDefault: true),
                    Choice(title: Self.caption(fallback), action: .unsubscribe(fallback), isCancel: false, isDefault: false)]
        case .failed(_, nil):
            return [Choice(title: "OK", action: .dismiss, isCancel: true, isDefault: true)]
        }
    }

    /// The status line once a method has done its part.
    static func doneLine(_ method: UnsubscribeOffer.Method, sender: String) -> String {
        switch method {
        case .oneClick: return "Unsubscribed from \(shownSender(sender))."   // also the status line
        case .email: return "Unsubscribe email on its way."
        case .web: return "Unsubscribe page opened."
        }
    }

    /// The failure alert's button for a fallback method.
    public static func caption(_ method: UnsubscribeOffer.Method) -> String {
        switch method {
        case .oneClick: return "Unsubscribe"
        case .email: return "Send Unsubscribe Email"
        case .web: return "Open Unsubscribe Page"
        }
    }

    /// Why a one-click POST failed, naming the host (never the full URL, which carries a token).
    static func reason(_ result: OneClickResult, url: URL) -> String {
        let host = ShownHost.of(url) ?? "The sender"
        switch result {
        case .refused: return "\(host) did not accept the request."
        case .unreachable: return "\(host) could not be reached."
        case .notAllowed, .done: return "The sender's unsubscribe address is not a secure web address."
        }
    }
}
