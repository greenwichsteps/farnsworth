import Foundation
import MailStore

/// What to offer under the search field as the user types (GRE-202).
///
/// Another Mac mail app renders matched operators as chips in the field with autocomplete behind them. This is
/// the same idea through SwiftUI's own `.searchSuggestions`, which is what `.searchable` already
/// supports — a bespoke token field would mean rebuilding the toolbar's search control.
///
/// Pure, so the rules are tested without SwiftUI.
public struct SearchSuggestion: Identifiable, Equatable, Sendable {
    /// The whole query this suggestion would replace the current one with. Whole, not a fragment:
    /// completing `from:le` has to keep `invoice is:unread` that was typed before it.
    public let query: String
    /// What the row says.
    public let title: String
    /// The grey half, naming what kind of thing this is.
    public let detail: String?

    public var id: String { query + (detail ?? "") }
}

public enum SearchSuggestions {
    /// Every operator worth offering, with the words a person might reach for.
    static let operators: [(token: String, detail: String)] = [
        ("from:", "Sender"),
        ("to:", "Recipient"),
        ("subject:", "Subject"),
        ("label:", "Label"),
        ("has:attachment", "Has an attachment"),
        ("is:unread", "Unread"),
        ("is:read", "Read"),
        ("is:starred", "Starred"),
        ("is:important", "Important"),
    ]

    /// Suggestions for a query, given what the account actually holds.
    ///
    /// Keyed on the LAST token, because that is the one being typed. Everything before it is kept
    /// verbatim, which is what lets a suggestion be applied by replacing the whole field.
    ///
    /// - `labels`: user label names, for completing `label:`.
    /// - `senders`: addresses seen recently, for completing `from:` and `to:`.
    public static func suggestions(for query: String, labels: [String], senders: [String],
                                   limit: Int = 8) -> [SearchSuggestion] {
        // A trailing space means the last token is finished, so there is nothing being typed.
        guard !query.isEmpty, !query.hasSuffix(" ") else { return [] }
        let tokens = query.split(separator: " ", omittingEmptySubsequences: false).map(String.init)
        guard let last = tokens.last, !last.isEmpty else { return [] }
        let prefix = tokens.dropLast().joined(separator: " ")
        func complete(_ token: String, _ title: String, _ detail: String?) -> SearchSuggestion {
            SearchSuggestion(query: prefix.isEmpty ? token : "\(prefix) \(token)",
                             title: title, detail: detail)
        }

        // Halfway through a VALUE: `from:le`, `label:mer`.
        if let colon = last.firstIndex(of: ":") {
            let name = last[last.startIndex..<colon].lowercased()
            let typed = String(last[last.index(after: colon)...]).lowercased()
            let pool: [String]
            switch name {
            case "from", "to": pool = senders
            case "label", "in": pool = labels
            default: pool = []
            }
            let matches = pool.filter { typed.isEmpty || $0.lowercased().contains(typed) }
            if !matches.isEmpty {
                return matches.prefix(limit).map {
                    // Quoted when it contains a space, or the rest of the name becomes a separate
                    // search term.
                    let value = $0.contains(" ") ? "\"\($0)\"" : $0
                    return complete("\(name):\(value)", $0,
                                    name == "label" || name == "in" ? "Label" : "Sender")
                }
            }
        }

        // Starting an operator: `fr`, `is:u`. Matched on the operator text so `is:un` finds
        // `is:unread`, and on the human words so `star` finds `is:starred`.
        let typed = last.lowercased()
        let operatorMatches = operators.filter {
            $0.token.hasPrefix(typed) || $0.detail.lowercased().hasPrefix(typed)
        }
        return operatorMatches.prefix(limit).map { complete($0.token, $0.token, $0.detail) }
    }
}
