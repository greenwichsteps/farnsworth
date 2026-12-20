import Foundation

/// The shortest date this app shows: `5/2/26` in en_US, `02.05.26` in de_DE.
///
/// One definition with two callers, because the two are the same form by design rather than by
/// coincidence. The message list drops to it for mail from an earlier year (`RelativeDate`, Gmail's
/// ladder), and the reading pane drops to it when the pane is too narrow for the full timestamp
/// (`ConversationDate.compact`, which is what Apple Mail does). Founder decision 2026-09-21: the
/// narrow pane shortens to the NUMERIC form, not to a shortened written one.
///
/// Locale-derived like every other date here. `Mdyy` is a request for numeric month, day and
/// two-digit year; the locale decides their order and their separator.
enum NumericDate {
    static func format(_ date: Date, calendar: Calendar = .current,
                       locale: Locale = .autoupdatingCurrent,
                       timeZone: TimeZone? = nil) -> String {
        formatter(calendar: calendar, locale: locale, timeZone: timeZone).string(from: date)
    }

    /// The formatter itself, for a caller formatting many dates (`RelativeDate.Batch`): building one
    /// and resolving its template is most of the cost, so a list of 600 rows builds it once, not 600
    /// times.
    static func formatter(calendar: Calendar = .current, locale: Locale = .autoupdatingCurrent,
                          timeZone: TimeZone? = nil) -> DateFormatter {
        let f = DateFormatter()
        f.calendar = calendar
        f.timeZone = timeZone ?? calendar.timeZone
        f.locale = locale
        f.setLocalizedDateFormatFromTemplate("Mdyy")
        return f
    }
}
