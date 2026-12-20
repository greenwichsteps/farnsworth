import Foundation

/// One calendar invitation, read from an email's `text/calendar` part (GRE-382). Untrusted input: every
/// field is plain text, capped at `ICSParser.maxField`, with control characters removed.
public struct CalendarInvite: Equatable, Sendable {
    public enum Method: String, Sendable { case request = "REQUEST", cancel = "CANCEL", reply = "REPLY" }
    public enum When: Equatable, Sendable {
        case date(year: Int, month: Int, day: Int)
        case time(Date)
    }
    public struct Person: Equatable, Sendable {
        public let name: String?
        public let email: String
        public init(name: String?, email: String) { self.name = name; self.email = email }
    }
    public struct Attendee: Equatable, Sendable {
        public let name: String?
        public let email: String
        /// The file's PARTSTAT (`ACCEPTED`, `TENTATIVE`, `DECLINED`, `NEEDS-ACTION`), uppercased.
        public let partstat: String?
    }

    public let method: Method
    public let uid: String
    public let recurrenceId: String?
    public let sequence: Int
    public let summary: String?
    public let start: When?
    public let end: When?
    public let location: String?
    public let organizer: Person?
    public let attendees: [Attendee]

    /// The attendee whose address is one of `addresses` (the account's address and its send-as aliases).
    public func attendee(matching addresses: [String]) -> Attendee? {
        let wanted = Set(addresses.map { $0.lowercased() })
        return attendees.first { wanted.contains($0.email.lowercased()) }
    }
}

/// RFC 5545, as much as an invitation needs: unfolding, parameters, escapes, DATE / DATE-TIME (UTC, TZID,
/// floating), and one VEVENT chosen from several. Anything else is ignored.
public enum ICSParser {
    /// A larger part is not read at all.
    public static let maxInput = 262_144
    /// Every text field is cut to this many characters.
    public static let maxField = 1_024

    typealias Line = (name: String, params: [String: String], value: String)

    public static func parse(_ text: String) -> CalendarInvite? {
        guard text.utf8.count <= maxInput else { return nil }
        let lines = unfold(text)
        var method: CalendarInvite.Method?
        var events: [[Line]] = []
        var current: [Line]?
        var nested = 0   // depth inside a component within the current VEVENT (a VALARM, say)
        for line in lines {
            guard let parts = split(line) else { continue }
            guard current != nil else {
                if parts.name == "METHOD" { method = CalendarInvite.Method(rawValue: parts.value.uppercased()) }
                else if parts.name == "BEGIN", parts.value.uppercased() == "VEVENT" { current = []; nested = 0 }
                continue
            }
            if parts.name == "BEGIN" {
                nested += 1
            } else if parts.name == "END" {
                if nested > 0 { nested -= 1 }
                else if parts.value.uppercased() == "VEVENT" {
                    events.append(current ?? [])
                    current = nil
                }
            } else if nested == 0 {
                current?.append(parts)
            }
        }
        guard let method, !events.isEmpty else { return nil }
        let chosen = events.first { $0.contains { $0.name == "RECURRENCE-ID" } } ?? events[0]
        func first(_ n: String) -> (params: [String: String], value: String)? {
            chosen.first { $0.name == n }.map { ($0.params, $0.value) }
        }
        guard let uid = first("UID").map({ clean($0.value) }), !uid.isEmpty else { return nil }
        let attendees = chosen.filter { $0.name == "ATTENDEE" }.compactMap { a -> CalendarInvite.Attendee? in
            guard let email = mailto(a.value) else { return nil }
            return .init(name: a.params["CN"].map(clean), email: email, partstat: a.params["PARTSTAT"]?.uppercased())
        }
        let organizer = first("ORGANIZER").flatMap { o in
            mailto(o.value).map { CalendarInvite.Person(name: o.params["CN"].map(clean), email: $0) }
        }
        return CalendarInvite(
            method: method, uid: uid,
            recurrenceId: first("RECURRENCE-ID").map { clean($0.value) },
            sequence: first("SEQUENCE").flatMap { Int($0.value.trimmingCharacters(in: .whitespaces)) } ?? 0,
            summary: first("SUMMARY").map { clean(unescape($0.value)) },
            start: first("DTSTART").flatMap(when), end: first("DTEND").flatMap(when),
            location: first("LOCATION").map { clean(unescape($0.value)) },
            organizer: organizer, attendees: attendees)
    }

    /// Lines joined where the next starts with a space or tab (RFC 5545 3.1).
    static func unfold(_ text: String) -> [String] {
        var out: [String] = []
        for raw in text.replacingOccurrences(of: "\r\n", with: "\n").split(separator: "\n", omittingEmptySubsequences: false) {
            if let f = raw.first, f == " " || f == "\t", !out.isEmpty { out[out.count - 1] += raw.dropFirst() }
            else { out.append(String(raw)) }
        }
        return out
    }

    /// `NAME;P1=V1;P2="V,2":value`. Parameter values may be quoted; the first unquoted colon ends them.
    static func split(_ line: String) -> Line? {
        var inQuotes = false
        guard let colon = line.firstIndex(where: { c in
            if c == "\"" { inQuotes.toggle() }
            return c == ":" && !inQuotes
        }) else { return nil }
        let head = line[..<colon].split(separator: ";", omittingEmptySubsequences: false)
        guard let name = head.first.map({ $0.uppercased() }), !name.isEmpty else { return nil }
        var params: [String: String] = [:]
        for p in head.dropFirst() {
            let kv = p.split(separator: "=", maxSplits: 1)
            guard kv.count == 2 else { continue }
            params[kv[0].uppercased()] = kv[1].trimmingCharacters(in: CharacterSet(charactersIn: "\""))
        }
        return (name, params, String(line[line.index(after: colon)...]))
    }

    static func unescape(_ s: String) -> String {
        var out = ""; var escaped = false
        for c in s {
            if escaped {
                switch c { case "n", "N": out.append("\n"); default: out.append(c) }
                escaped = false
            } else if c == "\\" { escaped = true } else { out.append(c) }
        }
        return out
    }

    /// Plain, capped text: control and format characters (bidi overrides, zero-width spaces) and U+2028/2029
    /// removed, newline kept, trimmed, cut to `maxField`.
    public static func clean(_ s: String) -> String {
        let kept = s.unicodeScalars.filter { u in
            if u == "\n" { return true }
            if u == "\u{2028}" || u == "\u{2029}" { return false }
            if CharacterSet.controlCharacters.contains(u) { return false }
            return u.properties.generalCategory != .format
        }
        return String(String(String.UnicodeScalarView(kept)).trimmingCharacters(in: .whitespacesAndNewlines).prefix(maxField))
    }

    static func mailto(_ value: String) -> String? {
        let v = value.trimmingCharacters(in: .whitespaces)
        let address = v.lowercased().hasPrefix("mailto:") ? String(v.dropFirst(7)) : v
        let cleaned = clean(address)
        return cleaned.contains("@") ? cleaned : nil
    }

    static func when(_ p: (params: [String: String], value: String)) -> CalendarInvite.When? {
        let v = p.value.trimmingCharacters(in: .whitespaces)
        if p.params["VALUE"]?.uppercased() == "DATE" || v.count == 8 {
            guard v.count == 8, let y = Int(v.prefix(4)), let m = Int(v.dropFirst(4).prefix(2)),
                  let d = Int(v.suffix(2)) else { return nil }
            return .date(year: y, month: m, day: d)
        }
        let utc = v.hasSuffix("Z")
        let digits = utc ? String(v.dropLast()) : v
        let zone: TimeZone
        if utc {
            zone = TimeZone(identifier: "UTC")!
        } else if let id = p.params["TZID"] {
            guard let known = timeZone(id) else { return nil }   // an unknown zone is not guessed at
            zone = known
        } else {
            zone = .current   // floating: read in the viewer's zone
        }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = zone; f.dateFormat = "yyyyMMdd'T'HHmmss"
        return f.date(from: digits).map(CalendarInvite.When.time)
    }

    /// An IANA name, or one of the Windows names Outlook writes (review focus 1).
    static func timeZone(_ raw: String) -> TimeZone? {
        var name = raw.trimmingCharacters(in: CharacterSet(charactersIn: "\"/ "))
        if let prefix = name.range(of: "tzone://Microsoft/", options: [.anchored, .caseInsensitive]) {
            name.removeSubrange(prefix)
        }
        name = name.trimmingCharacters(in: CharacterSet(charactersIn: "\"/ "))
        return TimeZone(identifier: name) ?? windows[name].flatMap(TimeZone.init(identifier:))
    }

    /// Windows zone names to their CLDR golden IANA zones (windowsZones.xml, territory 001).
    static let windows: [String: String] = [
        "Pacific Standard Time": "America/Los_Angeles", "Mountain Standard Time": "America/Denver",
        "US Mountain Standard Time": "America/Phoenix", "Central Standard Time": "America/Chicago",
        "Eastern Standard Time": "America/New_York", "US Eastern Standard Time": "America/Indianapolis",
        "Alaskan Standard Time": "America/Anchorage", "Hawaiian Standard Time": "Pacific/Honolulu",
        "Atlantic Standard Time": "America/Halifax", "Canada Central Standard Time": "America/Regina",
        "Newfoundland Standard Time": "America/St_Johns", "Pacific Standard Time (Mexico)": "America/Tijuana",
        "Mexico Standard Time": "America/Mexico_City", "Central America Standard Time": "America/Guatemala",
        "SA Pacific Standard Time": "America/Bogota", "SA Eastern Standard Time": "America/Cayenne",
        "E. South America Standard Time": "America/Sao_Paulo", "Argentina Standard Time": "America/Buenos_Aires",
        "Venezuela Standard Time": "America/Caracas",
        "GMT Standard Time": "Europe/London", "Greenwich Standard Time": "Atlantic/Reykjavik",
        "W. Europe Standard Time": "Europe/Berlin", "Central Europe Standard Time": "Europe/Budapest",
        "Central European Standard Time": "Europe/Warsaw", "Romance Standard Time": "Europe/Paris",
        "GTB Standard Time": "Europe/Bucharest", "FLE Standard Time": "Europe/Kyiv",
        "E. Europe Standard Time": "Europe/Chisinau", "Russian Standard Time": "Europe/Moscow",
        "Turkey Standard Time": "Europe/Istanbul",
        "Morocco Standard Time": "Africa/Casablanca", "South Africa Standard Time": "Africa/Johannesburg",
        "W. Central Africa Standard Time": "Africa/Lagos", "E. Africa Standard Time": "Africa/Nairobi",
        "Egypt Standard Time": "Africa/Cairo",
        "Israel Standard Time": "Asia/Jerusalem", "Arab Standard Time": "Asia/Riyadh",
        "Arabian Standard Time": "Asia/Dubai", "Iran Standard Time": "Asia/Tehran",
        "Azerbaijan Standard Time": "Asia/Baku", "West Asia Standard Time": "Asia/Tashkent",
        "Pakistan Standard Time": "Asia/Karachi", "India Standard Time": "Asia/Kolkata",
        "Nepal Standard Time": "Asia/Kathmandu", "Bangladesh Standard Time": "Asia/Dhaka",
        "Sri Lanka Standard Time": "Asia/Colombo", "Myanmar Standard Time": "Asia/Yangon",
        "SE Asia Standard Time": "Asia/Bangkok", "North Asia Standard Time": "Asia/Krasnoyarsk",
        "Ekaterinburg Standard Time": "Asia/Yekaterinburg", "China Standard Time": "Asia/Shanghai",
        "Taipei Standard Time": "Asia/Taipei", "Singapore Standard Time": "Asia/Singapore",
        "Tokyo Standard Time": "Asia/Tokyo", "Korea Standard Time": "Asia/Seoul",
        "AUS Eastern Standard Time": "Australia/Sydney", "E. Australia Standard Time": "Australia/Brisbane",
        "Cen. Australia Standard Time": "Australia/Adelaide", "W. Australia Standard Time": "Australia/Perth",
        "Tasmania Standard Time": "Australia/Hobart", "New Zealand Standard Time": "Pacific/Auckland",
        "Dateline Standard Time": "Etc/GMT+12", "UTC-11": "Etc/GMT+11", "UTC+12": "Etc/GMT-12",
        "UTC": "UTC",
    ]
}
