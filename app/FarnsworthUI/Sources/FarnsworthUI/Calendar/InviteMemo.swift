import MailStore

/// The parsed invitation per stored message (GRE-382). `ReadingPaneModel` renders a message on every load,
/// fill and refresh, and the .ics is sender-sized input up to 256 KB: parsing it each time was main-actor
/// work for nothing. Keyed by account and message id and checked against the text itself, so a re-fetched
/// part that differs is parsed again. Bounded: past `limit` entries it starts over.
struct InviteMemo {
    static let limit = 64

    private struct Entry { let text: String; let invite: CalendarInvite? }
    private var entries: [String: Entry] = [:]
    private let parse: (String) -> CalendarInvite?

    init(parse: @escaping (String) -> CalendarInvite? = { ICSParser.parse($0) }) { self.parse = parse }

    var count: Int { entries.count }

    mutating func invite(accountId: String, messageId: String, text: String?) -> CalendarInvite? {
        guard let text else { return nil }
        let key = accountId + "\u{1F}" + messageId
        if let hit = entries[key], hit.text == text { return hit.invite }
        let parsed = parse(text)
        if entries.count >= Self.limit { entries.removeAll() }
        entries[key] = Entry(text: text, invite: parsed)
        return parsed
    }
}
