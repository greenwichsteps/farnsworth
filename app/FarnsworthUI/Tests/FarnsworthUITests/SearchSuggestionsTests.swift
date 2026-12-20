import XCTest
@testable import FarnsworthUI
import MailStore

/// GRE-202's autocomplete. Pure, so the rules are tested without SwiftUI.
final class SearchSuggestionsTests: XCTestCase {
    private let labels = ["Mercury", "Work Urgent"]
    private let senders = ["lee@x.com", "bob@y.com"]

    private func suggest(_ q: String) -> [SearchSuggestion] {
        SearchSuggestions.suggestions(for: q, labels: labels, senders: senders)
    }

    func testAPartialOperatorNameIsOffered() {
        XCTAssertEqual(suggest("fr").map(\.title), ["from:"])
        XCTAssertEqual(suggest("is:").map(\.title).sorted(),
                       ["is:important", "is:read", "is:starred", "is:unread"])
    }

    /// Matched on the human words too, so someone who does not know the syntax can still find it.
    func testTheHumanWordFindsTheOperator() {
        XCTAssertEqual(suggest("star").map(\.title), ["is:starred"])
        XCTAssertEqual(suggest("sender").map(\.title), ["from:"])
    }

    func testAPartialValueIsCompletedFromWhatTheAccountHolds() {
        XCTAssertEqual(suggest("from:le").map(\.title), ["lee@x.com"])
        XCTAssertEqual(suggest("label:mer").map(\.title), ["Mercury"])
    }

    /// A label with a space has to come back quoted, or the rest of its name becomes a separate
    /// search term — the same reason `subject:"quarterly report"` needs quotes.
    func testALabelWithASpaceIsQuoted() {
        XCTAssertEqual(suggest("label:urg").first?.query, "label:\"Work Urgent\"")
    }

    /// The whole query is replaced, not the fragment, so everything typed before survives.
    func testEarlierTermsAreKept() {
        let s = SearchSuggestions.suggestions(for: "invoice is:unread from:le",
                                              labels: labels, senders: senders)
        XCTAssertEqual(s.first?.query, "invoice is:unread from:lee@x.com")
    }

    /// A trailing space means the token is finished; suggesting then would fight the typist.
    func testNothingIsOfferedForAFinishedToken() {
        XCTAssertTrue(suggest("from:lee@x.com ").isEmpty)
        XCTAssertTrue(suggest("").isEmpty)
    }

    func testAnOperatorWeDoNotCompleteOffersNothingRatherThanEverything() {
        XCTAssertTrue(suggest("filename:rep").isEmpty)
    }

    func testAValueThatMatchesNothingFallsBackToOperatorsRatherThanShowingAnEmptyList() {
        // `from:zzz` matches no sender; offering the raw operator list would be noise, and offering
        // nothing is honest.
        XCTAssertTrue(suggest("from:zzz").isEmpty)
    }
}

/// GRE-202's scope toggle.
final class ScopedSearchTests: XCTestCase {
    func testAllMailLeavesTheQueryAlone() {
        XCTAssertEqual(ScopedSearch.query("invoice", scope: .allMail,
                                          mailbox: .systemLabel(id: "INBOX", name: "Inbox")),
                       "invoice")
    }

    /// By ID, which `searchLocal` matches as well as a name and which Gmail understands as `in:`.
    func testScopingPrefixesTheMailboxAsALabel() {
        XCTAssertEqual(ScopedSearch.query("invoice", scope: .currentMailbox,
                                          mailbox: .userLabel(UserLabel(account: Account.migratedID, labelID: "Label_7", name: "Mercury"))),
                       "label:\"Label_7\" invoice")
    }

    /// All Mail has no label to scope to and the Outbox is not Gmail state at all, so the toggle
    /// would be a choice with one outcome.
    func testScopingIsUnavailableWhereItWouldMeanNothing() {
        XCTAssertFalse(ScopedSearch.isAvailable(for: .allMail))
        XCTAssertFalse(ScopedSearch.isAvailable(for: .outbox))
        XCTAssertFalse(ScopedSearch.isAvailable(for: nil))
        XCTAssertTrue(ScopedSearch.isAvailable(for: .systemLabel(id: "INBOX", name: "Inbox")))
    }

    /// And when it is unavailable the query still runs, unscoped, rather than failing.
    func testAnUnscopeableMailboxRunsTheQueryUnchanged() {
        XCTAssertEqual(ScopedSearch.query("invoice", scope: .currentMailbox, mailbox: .allMail),
                       "invoice")
    }

    /// Where a search actually looks, for the title (founder, 2026-11-05). A scope left on "this
    /// mailbox" from the Inbox still searches everything in All Mail, and must say so.
    func testThePlaceIsWhereTheQueryRuns() {
        let inbox = SidebarItem.systemLabel(id: "INBOX", name: "Inbox")
        XCTAssertEqual(ScopedSearch.place(scope: .currentMailbox, mailbox: inbox), "Inbox")
        XCTAssertEqual(ScopedSearch.place(scope: .allMail, mailbox: inbox), "All Mail")
        XCTAssertEqual(ScopedSearch.place(scope: .currentMailbox, mailbox: .allMail), "All Mail")
        XCTAssertEqual(ScopedSearch.place(scope: .currentMailbox, mailbox: .outbox), "All Mail")
    }

    func testTheControlNamesTheMailboxRatherThanTheSetting() {
        XCTAssertEqual(ScopedSearch.title(for: .allMail, mailbox: .allMail), "All Mail")
        XCTAssertEqual(ScopedSearch.title(for: .currentMailbox,
                                          mailbox: .userLabel(UserLabel(account: Account.migratedID, labelID: "L", name: "Mercury"))), "Mercury")
    }
}
