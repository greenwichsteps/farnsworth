import Foundation

/// The message list's date column: Gmail's ladder, in the user's own locale (GRE-475).
///
/// **Time today, an abbreviated written date within this year, numeric before that.** Chosen over Apple
/// Mail and another Mac mail app's ladder (time, "Yesterday", then numeric for everything older) because recent
/// mail stays readable at a glance in a list you scan, and Gmail is the client people arrive from, so
/// the column reads familiar on day one. Founder decision 2026-09-21.
///
/// **Every form is locale-derived, never a hardcoded pattern.** This used to pin
/// `Locale(identifier: "en_US_POSIX")` with literal patterns, so the list showed `"HH:mm"` — 24-hour
/// time for everyone, whatever their Mac was set to — and English month and weekday names in every
/// locale. `en_US_POSIX` is the right locale for PARSING a fixed format and the wrong one for display.
/// macOS already carries the 12/24-hour preference and date order in System Settings, which is why
/// neither Apple Mail nor another Mac mail app offers a format setting of its own, and why we do not either.
///
/// `setLocalizedDateFormatFromTemplate` is what does that work: the templates below are field
/// requests, not layouts. `j` in particular means "the locale's preferred hour", which is the whole
/// 12/24-hour fix.
///
/// **What happens when the user changes that setting while the app is running** (verified in the real
/// app, 2026-09-21, by forcing `AppleICUForce24HourTime` and watching): the MESSAGE LIST follows
/// within one sync tick, 15s focused, because `syncNow` calls `reloadList` and every row's date string
/// is rebuilt there. Since overnight perf P5 an idle tick skips that reload, so `syncNow` keys the skip
/// on a fingerprint of the date formats (`MailboxCoordinator.dateFormatFingerprint`: the locale's
/// `jmm`/`yMMMd` patterns and the time zone) as well as on the store and the day; a changed setting
/// still reloads on the next tick. The fingerprint's pick-up of the live setting is reasoned from the
/// same `.autoupdatingCurrent` locale the formatters use, not re-verified in the real app. The OPEN READING PANE does not, because `refreshMessages` early-returns unless the
/// set of message ids changed (GRE-449, so a reload cannot churn row identity or reset web-view
/// scroll); it corrects when the conversation is reopened. Both were judged fine, since changing a
/// clock format is a once-a-year action.
///
/// Two things this cost, both worth not repeating. The setting is in **Date & Time**, not Language &
/// Region, on macOS 27. And a bare `swiftc` probe reported `hourCycle: oneToTwelve` with the override
/// active, i.e. it said this fix did not work, and it was WRONG: an unbundled binary does not resolve
/// the global domain the way a real app does. CLAUDE.md already records that probe apps lie about
/// keyboard focus; they lie about preferences too. Test in the real app.
public enum RelativeDate {
    public static func format(_ date: Date, now: Date,
                              calendar: Calendar = .current,
                              locale: Locale = .autoupdatingCurrent) -> String {
        Batch(now: now, calendar: calendar, locale: locale).format(date)
    }

    /// The same ladder for many dates at once: one list build (All Mail, founder 2026-09-29). Building
    /// a `DateFormatter` and resolving its template per row was 72 of the 83 ms a 600-row list took to
    /// build, measured. A batch builds each of its three formatters at most once, and only when a date
    /// needs it, so the one-date `format` above costs what it always did.
    ///
    /// Made per BUILD, never kept: the paragraph above on changing the clock setting holds because
    /// every reload formats with the settings as they are then, and a formatter kept across reloads
    /// would freeze them.
    public final class Batch {
        private let now: Date
        private let calendar: Calendar
        private let locale: Locale
        private let thisYear: Int

        public init(now: Date, calendar: Calendar = .current, locale: Locale = .autoupdatingCurrent) {
            self.now = now; self.calendar = calendar; self.locale = locale
            thisYear = calendar.component(.year, from: now)
        }

        private lazy var time = formatter("jmm")        // 10:42 AM / 10:42
        private lazy var monthDay = formatter("MMMd")   // Sep 14 / 14. Sept.
        // The same numeric form the reading pane falls back to at narrow widths, defined once.
        private lazy var numeric = NumericDate.formatter(calendar: calendar, locale: locale)

        private func formatter(_ template: String) -> DateFormatter {
            let f = DateFormatter()
            f.calendar = calendar
            f.timeZone = calendar.timeZone
            f.locale = locale
            f.setLocalizedDateFormatFromTemplate(template)
            return f
        }

        public func format(_ date: Date) -> String {
            if calendar.isDate(date, inSameDayAs: now) { return time.string(from: date) }
            if calendar.component(.year, from: date) == thisYear { return monthDay.string(from: date) }
            return numeric.string(from: date)
        }
    }
}
