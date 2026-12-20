import Foundation
import MailStore

/// One address offered under a To, Cc or Bcc field as the user types (founder, 2026-09-29,
/// parity with other Mac mail apps).
public struct RecipientSuggestion: Identifiable, Equatable, Sendable {
    /// The WHOLE field this suggestion would leave behind, the address being typed replaced by the
    /// chosen one and a separator after it, ready for the next. Whole, as `SearchSuggestion.query` is:
    /// the platform's completion replaces the field's text, and the addresses already typed must stay.
    public let completion: String
    /// The name, or the address when there is no name.
    public let title: String
    /// The address, when `title` is a name.
    public let detail: String?
    /// The address, lowercased: what the row's avatar looks a photo up by.
    public let address: String

    public init(completion: String, title: String, detail: String?, address: String? = nil) {
        self.completion = completion; self.title = title; self.detail = detail
        self.address = (address ?? detail ?? title).lowercased()
    }

    public var id: String { completion }
}

/// Pure, so the rules are tested without SwiftUI.
public enum RecipientSuggestions {
    /// The merged book and contacts with everything a keystroke needs precomputed (lowercased email
    /// and name, name words), built once per change of either, so a query only filters and ranks.
    public struct Index: Sendable {
        struct Item: Sendable {
            let entry: AddressBookEntry
            let email: String
            let name: String?
            let words: [Substring]
        }
        let items: [Item]
        public static let empty = Index(items: [])
    }

    /// Merges `contacts` into `book` (see `suggestions(for:book:contacts:limit:)`) and indexes it.
    public static func index(book: [AddressBookEntry], contacts: [ResolvedContact] = []) -> Index {
        Index(items: enriched(book, with: contacts).map { entry in
            let name = entry.name?.lowercased()
            return Index.Item(entry: entry, email: entry.email.lowercased(), name: name,
                              words: name?.split(whereSeparator: { $0 == " " || $0 == "-" || $0 == "." }) ?? [])
        })
    }

    /// Merge, index and query in one call: for tests and callers with nothing to keep.
    public static func suggestions(for field: String, book: [AddressBookEntry],
                                   contacts: [ResolvedContact] = [],
                                   limit: Int = 6) -> [RecipientSuggestion] {
        suggestions(for: field, index: index(book: book, contacts: contacts), limit: limit)
    }

    /// Suggestions for the address being typed at the END of `field`, from `index` (the sending
    /// account's `MailStore.addressBook` plus its contacts and the Mac's).
    ///
    /// Matches the start of the address, of the name, or of any word of the name ("lee" finds
    /// "Ann Lee"). Ranked by how much you have written to them, then heard from them, then how
    /// recently: someone you email every week comes before a newsletter that writes daily. A contact
    /// never mailed has no counts, so it comes after everyone written to or heard from.
    ///
    /// A contact's name replaces a missing or mail-derived one, and a contact the book lacks is offered
    /// with no counts. Own addresses must already be left out of both.
    public static func suggestions(for field: String, index: Index, limit: Int = 6) -> [RecipientSuggestion] {
        let (kept, typedRaw) = split(field)
        let typed = typedRaw.trimmingCharacters(in: .whitespaces).lowercased()
        guard !typed.isEmpty, limit > 0 else { return [] }
        let already = Set(AddressParser.emails(kept).map { $0.lowercased() })

        let matches = index.items.filter { item in
            guard !already.contains(item.email) else { return false }
            if item.email.hasPrefix(typed) { return true }
            guard let name = item.name else { return false }
            return name.hasPrefix(typed) || item.words.contains { $0.hasPrefix(typed) }
        }
        // A finished address is not a question: the one typed exactly, and nothing else to offer.
        if matches.count == 1, matches[0].email == typed { return [] }

        // Only the first `limit` are shown, so keep a small sorted prefix instead of sorting every match.
        let before: (Index.Item, Index.Item) -> Bool = { li, ri in
            // The address typed exactly comes first (review 3-compose-send #6): the list's first row is
            // what Tab and Return take, and a longer address it is a prefix of (sam@acme.com.au for
            // sam@acme.com) must not take its place however often it is written to.
            if (li.email == typed) != (ri.email == typed) { return li.email == typed }
            let l = li.entry, r = ri.entry
            if l.sentCount != r.sentCount { return l.sentCount > r.sentCount }
            if l.receivedCount != r.receivedCount { return l.receivedCount > r.receivedCount }
            let ld = l.lastSeen ?? .distantPast, rd = r.lastSeen ?? .distantPast
            if ld != rd { return ld > rd }
            return li.email < ri.email
        }
        var ranked: [Index.Item] = []
        for item in matches {
            if ranked.count == limit, !before(item, ranked[limit - 1]) { continue }
            let at = ranked.firstIndex { before(item, $0) } ?? ranked.count
            ranked.insert(item, at: at)
            if ranked.count > limit { ranked.removeLast() }
        }
        let lead = kept.isEmpty ? "" : kept + " "
        return ranked.map { item in
            let entry = item.entry
            let name = entry.name.flatMap { $0.isEmpty ? nil : $0 }
            let formatted = AddressParser.format([EmailAddress(name: name, email: entry.email)])
            return RecipientSuggestion(completion: lead + formatted + ", ",
                                       title: name ?? entry.email,
                                       detail: name == nil ? nil : entry.email,
                                       address: entry.email)
        }
    }

    /// The address being typed at the end of `field`, lowercased, when it already reads as a whole
    /// address (something@domain.tld), else nil. Then only that same address may be taken by Tab or
    /// Return (`SuggestionNavigation`), never a longer one it happens to be the start of.
    static func completeTypedAddress(in field: String) -> String? {
        let typed = split(field).typed.trimmingCharacters(in: .whitespaces).lowercased()
        guard typed.range(of: #"^[^@\s<>,"]+@[^@\s<>,"]+\.[a-z]{2,}$"#, options: .regularExpression) != nil
        else { return nil }
        return typed
    }

    /// `book` with each contact's name applied, and the contacts the book lacks added with no counts.
    private static func enriched(_ book: [AddressBookEntry], with contacts: [ResolvedContact]) -> [AddressBookEntry] {
        guard !contacts.isEmpty else { return book }
        var byAddress: [String: String] = [:]
        for c in contacts {
            if let name = c.name, !name.isEmpty { byAddress[c.address.lowercased()] = name }
        }
        var seen = Set<String>()
        var out = book.map { entry -> AddressBookEntry in
            let key = entry.email.lowercased()
            seen.insert(key)
            guard let name = byAddress[key] else { return entry }
            return AddressBookEntry(email: entry.email, name: name, sentCount: entry.sentCount,
                                    receivedCount: entry.receivedCount, lastSeen: entry.lastSeen)
        }
        for c in contacts {
            let key = c.address.lowercased()
            guard seen.insert(key).inserted else { continue }
            out.append(AddressBookEntry(email: key, name: byAddress[key], sentCount: 0, receivedCount: 0, lastSeen: nil))
        }
        return out
    }

    /// The field up to and including its last top-level comma, and the address being typed after it.
    /// Top-level as `AddressParser` means it: a comma inside `"Doe, John"` or `<...>` separates nothing.
    static func split(_ field: String) -> (kept: String, typed: String) {
        var inQuotes = false, angle = 0, escaped = false
        var lastComma: String.Index?
        for i in field.indices {
            let ch = field[i]
            if escaped { escaped = false; continue }
            switch ch {
            case "\\" where inQuotes: escaped = true
            case "\"": inQuotes.toggle()
            case "<" where !inQuotes: angle += 1
            case ">" where !inQuotes: if angle > 0 { angle -= 1 }
            case "," where !inQuotes && angle == 0: lastComma = i
            default: break
            }
        }
        guard let comma = lastComma else { return ("", field) }
        return (String(field[...comma]), String(field[field.index(after: comma)...]))
    }
}
