import Foundation

/// "Weekly on Monday, 4 times": Google's RRULE as one line for the invitation banner (GRE-382 redesign).
/// Only the common shapes are spelled out; anything else is "Repeats", never a wrong sentence.
enum RecurrenceText {
    /// `startWeekday` (1 = Sunday, as `Calendar` counts) names the day of a weekly rule with no BYDAY: Google
    /// stores "FREQ=WEEKLY;COUNT=4" and lets the start date say which day (seen live 2026-11-06).
    static func describe(_ recurrence: [String], isOccurrence: Bool, startWeekday: Int? = nil,
                         locale: Locale = Locale(identifier: "en_US")) -> String? {
        if isOccurrence { return "One occurrence of a repeating event" }
        guard let line = recurrence.first(where: { $0.uppercased().hasPrefix("RRULE:") }) else {
            return recurrence.isEmpty ? nil : "Repeats"
        }
        var parts: [String: String] = [:]
        for pair in line.dropFirst("RRULE:".count).split(separator: ";") {
            let kv = pair.split(separator: "=", maxSplits: 1)
            if kv.count == 2 { parts[kv[0].uppercased()] = String(kv[1]) }
        }
        let interval = parts["INTERVAL"].flatMap(Int.init) ?? 1
        guard interval >= 1, let unit = Self.unit(parts["FREQ"]?.uppercased()) else { return "Repeats" }
        var text = interval == 1 ? unit.every : "Every \(interval) \(unit.plural)"
        if unit.every == "Weekly" {
            if let byday = parts["BYDAY"] {
                if let days = Self.weekdays(byday, locale: locale) { text += " on " + days }
            } else if let w = startWeekday, (1...7).contains(w) {
                var calendar = Calendar(identifier: .gregorian)
                calendar.locale = locale
                text += " on " + calendar.weekdaySymbols[w - 1]
            }
        }
        if let count = parts["COUNT"].flatMap(Int.init), count > 0 {
            text += count == 1 ? ", once" : ", \(count) times"
        } else if let until = parts["UNTIL"].flatMap({ Self.untilText($0, locale: locale) }) {
            text += ", until " + until
        }
        return text
    }

    private static func unit(_ freq: String?) -> (every: String, plural: String)? {
        switch freq {
        case "DAILY": ("Daily", "days")
        case "WEEKLY": ("Weekly", "weeks")
        case "MONTHLY": ("Monthly", "months")
        case "YEARLY": ("Yearly", "years")
        default: nil
        }
    }

    /// "MO,WE" -> "Monday and Wednesday". Nil when any day is not a plain two-letter code (e.g. "1MO").
    private static func weekdays(_ s: String, locale: Locale) -> String? {
        let codes = ["SU", "MO", "TU", "WE", "TH", "FR", "SA"]
        var calendar = Calendar(identifier: .gregorian)
        calendar.locale = locale
        let names = calendar.weekdaySymbols
        var out: [String] = []
        for code in s.uppercased().split(separator: ",") {
            guard let i = codes.firstIndex(of: String(code)) else { return nil }
            out.append(names[i])
        }
        guard !out.isEmpty else { return nil }
        let f = ListFormatter()
        f.locale = locale
        return f.string(from: out)
    }

    /// UNTIL is `yyyyMMdd` or `yyyyMMddTHHmmssZ`; the date part is enough for the line.
    private static func untilText(_ s: String, locale: Locale) -> String? {
        let digits = s.prefix(8)
        guard digits.count == 8, let y = Int(digits.prefix(4)), let m = Int(digits.dropFirst(4).prefix(2)),
              let d = Int(digits.suffix(2)) else { return nil }
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC")!
        guard (1...12).contains(m), (1...31).contains(d),
              let date = utc.date(from: DateComponents(year: y, month: m, day: d)) else { return nil }
        let f = DateFormatter()
        f.timeZone = utc.timeZone
        f.locale = locale
        f.dateStyle = .medium
        return f.string(from: date)
    }
}
