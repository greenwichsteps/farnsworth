import Foundation

/// The conversation view's timestamp: "Sep 7, 2026 at 12:03 PM" in US English (GRE-447 spec §9.7).
///
/// Built from the system's abbreviated date and shortened time styles, never a hardcoded pattern, so
/// other locales get their own form (verified: en_GB "7 Sep 2026 at 12:03", de_DE
/// "7. Sept. 2026, 12:03").
enum ConversationDate {
    static func format(_ date: Date, locale: Locale = .autoupdatingCurrent,
                       calendar: Calendar = .autoupdatingCurrent,
                       timeZone: TimeZone = .autoupdatingCurrent) -> String {
        date.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened,
                                        locale: locale, calendar: calendar, timeZone: timeZone))
    }

    /// What a message row shows when the pane is too narrow for the full timestamp (GRE-450).
    ///
    /// Apple Mail's behaviour, and the founder's decision of 2026-09-21: `May 2, 2026 at 1:23 AM`
    /// becomes `5/2/26`, a NUMERIC date, not a shortened written one. The time goes with it. The
    /// sender's name is what the full timestamp was taking width from, and a name is worth more than
    /// a minute is, so the date gives way first and the name never truncates while a shorter date
    /// would have fitted.
    static func compact(_ date: Date, locale: Locale = .autoupdatingCurrent,
                        calendar: Calendar = .autoupdatingCurrent,
                        timeZone: TimeZone = .autoupdatingCurrent) -> String {
        NumericDate.format(date, calendar: calendar, locale: locale, timeZone: timeZone)
    }
}
