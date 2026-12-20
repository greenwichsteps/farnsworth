import XCTest
@testable import FarnsworthUI

/// The conversation view's timestamp (GRE-447 spec §9.7). Locale and time zone are pinned so the
/// result does not depend on the machine running the tests.
final class ConversationDateTests: XCTestCase {
    private let timeZone = TimeZone(identifier: "America/Los_Angeles")!

    private func september7At1203() -> (Date, Calendar) {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let date = calendar.date(from: DateComponents(year: 2026, month: 9, day: 7, hour: 12, minute: 3))!
        return (date, calendar)
    }

    func testUSEnglishReadsAsAMacMailAppWritesIt() {
        let (date, calendar) = september7At1203()
        // The character before PM is U+202F NARROW NO-BREAK SPACE, not an ordinary space. Typing a normal
        // space here produces a failure that looks identical on screen.
        XCTAssertEqual(ConversationDate.format(date, locale: Locale(identifier: "en_US"),
                                               calendar: calendar, timeZone: timeZone),
                       "Sep 7, 2026 at 12:03\u{202F}PM")
    }

    func testOtherLocalesGetTheirOwnFormRatherThanAHardcodedPattern() {
        let (date, calendar) = september7At1203()
        XCTAssertEqual(ConversationDate.format(date, locale: Locale(identifier: "de_DE"),
                                               calendar: calendar, timeZone: timeZone),
                       "7. Sept. 2026, 12:03")
    }

    /// GRE-450. The narrow form is NUMERIC and carries no time: Apple Mail's behaviour, and what the
    /// founder asked for explicitly over a shortened written date. Fails if the time comes back, or if
    /// the year grows to four digits, either of which would leave the name paying for the date again.
    func testTheNarrowFormIsANumericDateWithNoTime() {
        let (date, calendar) = september7At1203()
        XCTAssertEqual(ConversationDate.compact(date, locale: Locale(identifier: "en_US"),
                                                calendar: calendar, timeZone: timeZone),
                       "9/7/26")
    }

    /// The order and the separator come from the locale, as everywhere else: en_GB leads with the day
    /// and de_DE separates with full stops. Pinning real output rather than a pattern is what would
    /// catch a hardcoded "M/d/yy" reappearing.
    func testTheNarrowFormFollowsTheLocale() {
        let (date, calendar) = september7At1203()
        XCTAssertEqual(ConversationDate.compact(date, locale: Locale(identifier: "en_GB"),
                                                calendar: calendar, timeZone: timeZone),
                       "07/09/26")
        XCTAssertEqual(ConversationDate.compact(date, locale: Locale(identifier: "de_DE"),
                                                calendar: calendar, timeZone: timeZone),
                       "7.9.26")
    }

    /// The narrow form is the SAME form the message list uses for mail from an earlier year, which is
    /// why `NumericDate` exists rather than two templates that happen to match today.
    func testTheNarrowFormIsTheSameOneTheListUsesForOldMail() {
        let (date, calendar) = september7At1203()
        let nextYear = calendar.date(byAdding: .year, value: 1, to: date)!
        for id in ["en_US", "en_GB", "de_DE", "ja_JP"] {
            let locale = Locale(identifier: id)
            XCTAssertEqual(ConversationDate.compact(date, locale: locale, calendar: calendar,
                                                    timeZone: timeZone),
                           RelativeDate.format(date, now: nextYear, calendar: calendar, locale: locale),
                           "the pane's narrow date and the list's old-mail date differ in \(id)")
        }
    }
}
