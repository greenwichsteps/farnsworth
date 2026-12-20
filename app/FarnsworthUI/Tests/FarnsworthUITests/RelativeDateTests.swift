import XCTest
@testable import FarnsworthUI

/// The message list's date column (GRE-475): Gmail's ladder, in the user's own locale.
final class RelativeDateTests: XCTestCase {
    private var cal: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        return c
    }
    private func date(_ y: Int, _ mo: Int, _ d: Int, _ h: Int, _ mi: Int) -> Date {
        cal.date(from: DateComponents(year: y, month: mo, day: d, hour: h, minute: mi))!
    }
    /// Every test pins a locale. The production default is `.autoupdatingCurrent`, so leaving it out
    /// would make these pass or fail according to the machine running them.
    ///
    /// The result is normalised before comparison, and that is not cosmetic. macOS separates the time
    /// from AM/PM with a NARROW NO-BREAK SPACE (U+202F), not a plain space, so `"10:42 AM"` written in
    /// a test literal is a different string from the one the formatter returns and the failure reads
    /// `("10:42 AM") is not equal to ("10:42 AM")`. Measured, not guessed. Normalising here keeps the
    /// expectations readable and survives Apple changing the separator again, which is what produced
    /// this character in the first place.
    private func fmt(_ d: Date, now: Date, _ locale: String) -> String {
        RelativeDate.format(d, now: now, calendar: cal, locale: Locale(identifier: locale))
            .replacingOccurrences(of: "\u{202F}", with: " ")
            .replacingOccurrences(of: "\u{00A0}", with: " ")
    }

    // MARK: - Gmail's ladder

    func testTodayShowsTheTimeOnly() {
        let now = date(2026, 8, 18, 15, 0)
        XCTAssertEqual(fmt(date(2026, 8, 18, 10, 42), now: now, "en_US"), "10:42 AM")
    }

    /// Gmail has NO weekday step. Ours used to show "Sun" for anything inside seven days, which matched
    /// neither reference; a message from last week now reads as its date like any other this year.
    func testRecentMailShowsAWrittenDateNotAWeekday() {
        let now = date(2026, 8, 18, 15, 0)          // a Tuesday
        XCTAssertEqual(fmt(date(2026, 8, 16, 9, 0), now: now, "en_US"), "Aug 16")
    }

    func testEarlierThisYearShowsTheWrittenDate() {
        let now = date(2026, 8, 18, 15, 0)
        XCTAssertEqual(fmt(date(2026, 3, 2, 9, 0), now: now, "en_US"), "Mar 2")
    }

    /// Before this year goes NUMERIC, with a two-digit year, which is Gmail's form and also Apple
    /// Mail's. It used to read "Aug 3, 2024".
    func testBeforeThisYearGoesNumeric() {
        let now = date(2026, 8, 18, 15, 0)
        XCTAssertEqual(fmt(date(2024, 10, 1, 9, 0), now: now, "en_US"), "10/1/24")
    }

    /// The boundary is the calendar YEAR, not 365 days: the 31st of December is "12/31/25" on New
    /// Year's Day, one day later.
    func testTheBoundaryIsTheCalendarYear() {
        let newYear = date(2026, 1, 1, 9, 0)
        XCTAssertEqual(fmt(date(2025, 12, 31, 9, 0), now: newYear, "en_US"), "12/31/25")
        XCTAssertEqual(fmt(date(2026, 1, 1, 8, 0), now: newYear, "en_US"), "8:00 AM")
    }

    // MARK: - The locale bug this replaced

    /// The defect that prompted the change: the list pinned `en_US_POSIX` with a literal `"HH:mm"`, so
    /// it showed 24-hour time to everyone whatever their Mac was set to. Measured, not assumed: en_US
    /// is a 12-hour locale and en_GB a 24-hour one, and the same instant must read differently.
    func testTheClockFollowsTheLocaleRatherThanBeingHardcoded() {
        let now = date(2026, 8, 18, 15, 0)
        let t = date(2026, 8, 18, 15, 30)
        XCTAssertEqual(fmt(t, now: now, "en_US"), "3:30 PM")
        XCTAssertEqual(fmt(t, now: now, "en_GB"), "15:30")
    }

    /// Month names and field ORDER are locale-derived too, not just the clock. A hardcoded "MMM d"
    /// would give "Mar 2" everywhere; en_GB puts the day first and de_DE translates the month.
    func testWrittenDatesAreOrderedAndNamedByLocale() {
        let now = date(2026, 8, 18, 15, 0)
        let d = date(2026, 3, 2, 9, 0)
        XCTAssertEqual(fmt(d, now: now, "en_US"), "Mar 2")
        XCTAssertEqual(fmt(d, now: now, "en_GB"), "2 Mar")
        XCTAssertEqual(fmt(d, now: now, "de_DE"), "2. März")
    }

    /// And the numeric form: month-first in the US, day-first in the UK, dotted in Germany.
    func testNumericDatesAreOrderedByLocale() {
        let now = date(2026, 8, 18, 15, 0)
        let d = date(2024, 10, 1, 9, 0)
        XCTAssertEqual(fmt(d, now: now, "en_US"), "10/1/24")
        XCTAssertEqual(fmt(d, now: now, "en_GB"), "01/10/24")
        XCTAssertEqual(fmt(d, now: now, "de_DE"), "1.10.24")
    }

    // MARK: - One batch for a whole list (All Mail, 2026-09-29)

    /// A list build formats every row through ONE `Batch`, which keeps a formatter per rung. The tests
    /// above each use a fresh one, so a batch that handed a later date the wrong rung's formatter
    /// would pass them all. Here one batch takes the three rungs interleaved, twice, per locale.
    func testOneBatchGivesEveryRungTheSameAnswerAsAFreshFormat() {
        let now = date(2026, 8, 18, 15, 0)
        let dates = [date(2026, 8, 18, 10, 42), date(2024, 10, 1, 9, 0), date(2026, 3, 2, 9, 0),
                     date(2024, 10, 1, 9, 0), date(2026, 8, 18, 15, 30), date(2026, 3, 2, 9, 0)]
        for locale in ["en_US", "en_GB", "de_DE"] {
            let batch = RelativeDate.Batch(now: now, calendar: cal, locale: Locale(identifier: locale))
            for d in dates {
                XCTAssertEqual(batch.format(d),
                               RelativeDate.format(d, now: now, calendar: cal, locale: Locale(identifier: locale)),
                               "\(locale), \(d)")
            }
        }
    }
}
