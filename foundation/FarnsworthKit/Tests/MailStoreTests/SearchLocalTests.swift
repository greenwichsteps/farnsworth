import XCTest
@testable import MailStore

final class SearchLocalTests: XCTestCase {
    private let migrated: Set<String> = [Account.migratedID]

    private func seeded() async throws -> MailStore {
        let store = try MailStore()
        try await store.upsertThreads([Thread(id: "T1")])
        try await store.upsertMessages([
            Message(id: "M1", threadId: "T1", sender: "notifications@linear.app",
                    subject: "Issue due today", snippet: "seed wave"),
            Message(id: "M2", threadId: "T1", sender: "bob@x.com",
                    subject: "Lunch?", snippet: "tacos"),
        ])
        return store
    }

    func testMatchesOnATOKENPREFIX() async throws {
        // Founder-reported 2026-09-09: typing "linea" found nothing, because
        // FTS5Pattern(matchingAllTokensIn:) matches WHOLE tokens. Live-as-you-type is inherently
        // incremental — every keystroke before the last character of a word is a prefix — so without
        // this the field looks broken until you finish the word exactly.
        let store = try await seeded()

        let hits = try await store.searchLocal("linea", accounts: migrated)

        XCTAssertEqual(hits.map(\.id), ["M1"])
    }

    func testOnlyTheTokenUnderTheCursorIsAPrefix() async throws {
        // DELIBERATE CHANGE, GRE-389 review I-5. This used to assert that "iss du" found "issue due" —
        // every token wildcarded. That is not what Gmail does, and it is what made a short query
        // explode: "a" became `"a"*` and matched the whole index (128,766 hits on a synthetic 200k
        // mailbox). Earlier tokens are words the user finished typing; only the last one is still
        // being typed.
        let store = try await seeded()

        let lastPartial = try await store.searchLocal("issue du", accounts: migrated)   // finished "issue", typing "du"
        let earlierPartial = try await store.searchLocal("iss due", accounts: migrated) // "iss" was never finished

        XCTAssertEqual(lastPartial.map(\.id), ["M1"])
        XCTAssertTrue(earlierPartial.isEmpty)
    }

    func testAPrefixThatMatchesNothingStillReturnsNothing() async throws {
        let store = try await seeded()

        let hits = try await store.searchLocal("zzz", accounts: migrated)
        XCTAssertTrue(hits.isEmpty)
    }

    func testQuotesAndOperatorsInTheQueryDoNotBreakTheSearch() async throws {
        // The query is raw user input from a search field. FTS5 has its own syntax (quotes, NEAR, ^,
        // parens); an unsanitised pattern would throw and take the whole search down.
        let store = try await seeded()

        for hostile in ["\"", "linea\" OR \"", "NEAR(", "^linea", "a AND (b", "*", "-", ""] {
            _ = try await store.searchLocal(hostile, accounts: migrated)   // must not throw
        }
    }

    func testSearchBySubjectAndSender() async throws {
        let store = try MailStore()
        try await store.upsertThreads([Thread(id: "T1")])
        try await store.upsertMessages([
            Message(id: "M1", threadId: "T1", sender: "alice@x.com", subject: "Quarterly report", snippet: "numbers"),
            Message(id: "M2", threadId: "T1", sender: "bob@x.com", subject: "Lunch?", snippet: "tacos"),
        ])
        let bySubject = try await store.searchLocal("report", accounts: migrated)
        XCTAssertEqual(bySubject.map(\.id), ["M1"])
        let bySender = try await store.searchLocal("bob", accounts: migrated)
        XCTAssertEqual(bySender.map(\.id), ["M2"])
        let none = try await store.searchLocal("nonexistentterm", accounts: migrated)
        XCTAssertTrue(none.isEmpty)
    }
}

/// GRE-205: a search scoped to one account must not see, or be crowded out by, another account's mail.
final class SearchLocalAccountScopingTests: XCTestCase {
    /// Two accounts, each with its own message matching "budget", so a query that ignored the scope
    /// entirely would still pass, so the fixture has to force the two accounts to disagree.
    private func twoAccountStore() async throws -> MailStore {
        let store = try MailStore()
        try await store.upsertAccount(Account(id: "second", email: "second@x.com", sortIndex: 1))
        try await store.upsertThreads([Thread(id: "t-primary", accountId: Account.migratedID),
                                       Thread(id: "t-second", accountId: "second")])
        try await store.upsertMessages([
            Message(id: "m-primary", threadId: "t-primary", sender: "a@x.com", subject: "budget review",
                    snippet: "s", accountId: Account.migratedID),
            Message(id: "m-second", threadId: "t-second", sender: "b@x.com", subject: "budget forecast",
                    snippet: "s", accountId: "second"),
        ])
        return store
    }

    func testAScopeToOneAccountReturnsOnlyThatAccountsMatches() async throws {
        let store = try await twoAccountStore()

        let second = try await store.searchLocal("budget", accounts: ["second"])

        XCTAssertEqual(second.map(\.id), ["m-second"],
                       "a search scoped to the second account surfaced the first account's mail")
    }

    func testAnEmptyScopeMatchesNothingEvenWhenBothAccountsHaveHits() async throws {
        let store = try await twoAccountStore()

        let none = try await store.searchLocal("budget", accounts: [])

        XCTAssertTrue(none.isEmpty,
                      "an empty scope (a stale scope naming a removed account) must not widen to every account")
    }

    /// The defect this whole task exists to fix: an unscoped search's LIMIT applies to the union
    /// across every account, so a chatty account can fill the cap and starve the account actually in
    /// scope. Scoping only the ROWS afterward (which the row-building layer already did) cannot repair
    /// this, because by then the LIMIT has already decided which rows survived.
    func testTheLimitIsSpentOnlyOnTheScopedAccountsMatches() async throws {
        let store = try MailStore()
        try await store.upsertAccount(Account(id: "second", email: "second@x.com", sortIndex: 1))
        try await store.upsertThreads([Thread(id: "t-primary", accountId: Account.migratedID),
                                       Thread(id: "t-second", accountId: "second")])
        // The first account has FIVE newer matches; the second has ONE older one. A LIMIT of 1 applied
        // to the unscoped union keeps only a first-account row; applied after scoping to the second
        // account, it must keep that account's own (only) match.
        try await store.upsertMessages((0..<5).map {
            Message(id: "m-primary-\($0)", threadId: "t-primary", sender: "a@x.com", subject: "budget \($0)",
                    snippet: "s", internalDate: Date(timeIntervalSince1970: 1_000 + Double($0)),
                    accountId: Account.migratedID)
        } + [
            Message(id: "m-second", threadId: "t-second", sender: "b@x.com", subject: "budget forecast",
                    snippet: "s", internalDate: Date(timeIntervalSince1970: 1), accountId: "second"),
        ])

        let hits = try await store.searchLocal("budget", accounts: ["second"], limit: 1)

        XCTAssertEqual(hits.map(\.id), ["m-second"],
                       "the limit was spent on the OTHER account's matches instead of the scoped one's")
    }

    /// GRE-205 fix wave I4. The `label:` EXISTS subquery joined `message_label` on a bare
    /// `messageId = message.id`, with no `accountId` match -- the same class Task 4's fix round found
    /// in `summariesViaSQL`'s Q2/Q3. A bare message id can collide across accounts, and
    /// `message_label` rows are per-account, so without that second condition a label belonging to the
    /// OTHER account's colliding message would match here too.
    ///
    /// **The colliding message is added AFTER the label.** Not for any ordering constraint any more:
    /// `link` now takes the account straight from the `MessageLabel` it is given and scopes its SELECT
    /// to `id = ? AND accountId = ?` (GRE-205 Task 2/8), so it resolves to "second" correctly whether or
    /// not the primary account's colliding "M1" already exists. The order here instead mirrors the
    /// realistic shape this test means to catch: a second account's mail, with its OWN colliding id,
    /// turning up in a LATER sync after the first account has already been labelled -- which is exactly
    /// what `searchLocal`'s own join has to get right regardless of when either row arrived.
    func testALabelDoesNotLeakAcrossAccountsThatShareAMessageId() async throws {
        let store = try MailStore()
        try await store.upsertAccount(Account(id: "second", email: "second@x.com", sortIndex: 1))
        try await store.upsertThreads([Thread(id: "T1", accountId: Account.migratedID),
                                       Thread(id: "T1", accountId: "second")])
        try await store.upsertMessages([
            Message(id: "M1", threadId: "T1", sender: "b@x.com", subject: "hello",
                    snippet: "s", accountId: "second"),
        ])
        try await store.upsertLabels([Label(id: "L1", name: "Work", type: "user", accountId: "second")])
        try await store.upsertMessageLabels([MessageLabel(messageId: "M1", labelId: "L1", accountId: "second")])
        // NOW the collision: the SAME message id in the primary account too -- a real, live-verified
        // shape (GRE-205 morning slice: Gmail ids are time-derived, not random, so this is not
        // "astronomically unlikely"). Unlabelled.
        try await store.upsertMessages([
            Message(id: "M1", threadId: "T1", sender: "a@x.com", subject: "hello",
                    snippet: "s", accountId: Account.migratedID),
        ])

        let hits = try await store.searchLocal("label:Work", accounts: [Account.migratedID])

        XCTAssertTrue(hits.isEmpty,
                      "the primary account's colliding M1 matched a label that belongs to the OTHER account")
    }

    /// Same class as the test above, for the `is:unread` / `is:starred` / `is:important` / `is:read`
    /// EXISTS and NOT EXISTS clauses, which carried the identical unscoped join. See that test's
    /// comment for why the colliding message is added AFTER the label.
    func testIsUnreadDoesNotLeakAcrossAccountsThatShareAMessageId() async throws {
        let store = try MailStore()
        try await store.upsertAccount(Account(id: "second", email: "second@x.com", sortIndex: 1))
        try await store.upsertThreads([Thread(id: "T1", accountId: Account.migratedID),
                                       Thread(id: "T1", accountId: "second")])
        try await store.upsertMessages([
            Message(id: "M1", threadId: "T1", sender: "b@x.com", subject: "hello",
                    snippet: "s", accountId: "second"),
        ])
        try await store.upsertLabels([Label(id: "UNREAD", name: "UNREAD", type: "system", accountId: "second")])
        try await store.upsertMessageLabels([MessageLabel(messageId: "M1", labelId: "UNREAD", accountId: "second")])
        try await store.upsertMessages([
            Message(id: "M1", threadId: "T1", sender: "a@x.com", subject: "hello",
                    snippet: "s", accountId: Account.migratedID),
        ])

        let hits = try await store.searchLocal("is:unread", accounts: [Account.migratedID])

        XCTAssertTrue(hits.isEmpty,
                      "the primary account's colliding M1 read as unread because of the OTHER account's label")
    }
}

/// Bounding as-you-type (GRE-389 review I-5). Measured by the reviewer on a synthetic 200k index:
/// `"a"*` matched 128,766 messages and built ~64k summaries, seconds per keystroke, one task per key.
final class SearchLocalBoundsTests: XCTestCase {
    private func store(messages: Int) async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertLabels([Label(id: "INBOX", name: "Inbox", type: "system")])
        try await s.upsertThreads((0..<messages).map { Thread(id: "t\($0)") })
        try await s.upsertMessages((0..<messages).map {
            Message(id: "m\($0)", threadId: "t\($0)", sender: "a@b.com", subject: "alpha bravo \($0)",
                    internalDate: Date(timeIntervalSince1970: TimeInterval($0)))
        })
        return s
    }

    func testHonoursAMatchLimit() async throws {
        let s = try await store(messages: 40)

        let hits = try await s.searchLocal("alpha", accounts: [Account.migratedID], limit: 10)

        XCTAssertEqual(hits.count, 10)
    }

    func testTheLimitKeepsTheNEWESTMatches() async throws {
        // A cap that returned an arbitrary 10 would be worse than useless: the list is newest-first, so
        // a truncated search must keep the head of that order, not a random slice of it.
        let s = try await store(messages: 40)

        let hits = try await s.searchLocal("alpha", accounts: [Account.migratedID], limit: 3)

        XCTAssertEqual(hits.map(\.id), ["m39", "m38", "m37"])
    }

    func testNoLimitStillReturnsEverything() async throws {
        // The CLI and the hybrid `Search` coordinator want the full set; the cap is an app-side choice.
        let s = try await store(messages: 40)

        let hits = try await s.searchLocal("alpha", accounts: [Account.migratedID])

        XCTAssertEqual(hits.count, 40)
    }

    func testOnlyTheFinalTokenIsPrefixMatched() async throws {
        // Prefixing EVERY token is what made a short query explode: "a" became `"a"*`, matching the
        // whole index. Earlier tokens are words the user finished typing, so only the one under the
        // cursor gets the wildcard — the same bargain Gmail and Spotlight make.
        let s = try MailStore()
        try await s.upsertLabels([Label(id: "INBOX", name: "Inbox", type: "system")])
        try await s.upsertThreads([Thread(id: "t1")])
        try await s.upsertMessages([Message(id: "m1", threadId: "t1", sender: "a@b.com",
                                            subject: "alpha bravo",
                                            internalDate: Date(timeIntervalSince1970: 1))])

        let finished = try await s.searchLocal("alpha bra", accounts: [Account.migratedID])     // last token partial -> matches
        let unfinished = try await s.searchLocal("alph bravo", accounts: [Account.migratedID])  // FIRST token partial -> does not

        XCTAssertEqual(finished.map(\.id), ["m1"])
        XCTAssertTrue(unfinished.isEmpty, "a partial EARLIER token must not wildcard-match")
    }

    func testASingleTokenIsStillPrefixMatched() async throws {
        // The founder's original report: typing "linea" must find "linear". A single token IS the last
        // token, so it keeps its wildcard.
        let s = try MailStore()
        try await s.upsertLabels([Label(id: "INBOX", name: "Inbox", type: "system")])
        try await s.upsertThreads([Thread(id: "t1")])
        try await s.upsertMessages([Message(id: "m1", threadId: "t1", sender: "a@b.com",
                                            subject: "linear notification",
                                            internalDate: Date(timeIntervalSince1970: 1))])

        let hits = try await s.searchLocal("linea", accounts: [Account.migratedID])

        XCTAssertEqual(hits.map(\.id), ["m1"])
    }
}

/// Where the as-you-type minimum actually has to live (GRE-389 second review, Important 1).
final class SearchLocalShortTokenTests: XCTestCase {
    /// The sender deliberately contains NO standalone one-letter token. `a@b.com` would tokenize to
    /// "a", "b", "com", so an unwildcarded `"a"` would match it legitimately and the test would fail
    /// for a reason that has nothing to do with the wildcard.
    private func store() async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertLabels([Label(id: "INBOX", name: "Inbox", type: "system")])
        try await s.upsertThreads([Thread(id: "T1")])
        try await s.upsertMessages([Message(id: "M1", threadId: "T1", sender: "zeta@qq.example",
                                            subject: "alpha bravo",
                                            internalDate: Date(timeIntervalSince1970: 1))])
        return s
    }

    func testAOneCharacterFinalTokenIsNotWildcarded() async throws {
        // `MailboxCoordinator` gates as-you-type on the whole QUERY being 2+ characters, but the
        // explosion is a property of the final TOKEN. "a@" is two characters and ONE token, so it
        // sailed through that guard and built `"a"*` — the exact pattern the reviewer measured at
        // 128,766 matches. And the LIMIT does not cover it: there is no index on `message.internalDate`,
        // so SQLite materialises every match and sorts before LIMIT applies.
        //
        // "a@" is not contrived: it is the first two characters of searching for any email address.
        let s = try await store()

        let hits = try await s.searchLocal("a@", accounts: [Account.migratedID])

        XCTAssertTrue(hits.isEmpty, "a one-character token must match whole, not prefix the index")
    }

    func testATwoCharacterFinalTokenStillIsWildcarded() async throws {
        // The boundary the other way — the minimum must not swallow real prefixes.
        let s = try await store()

        let hits = try await s.searchLocal("al", accounts: [Account.migratedID])

        XCTAssertEqual(hits.map(\.id), ["M1"])
    }

    func testAOneCharacterTokenStillMatchesItselfExactly() async throws {
        // Not wildcarded is not the same as ignored: a genuine one-letter word must still be findable.
        //
        // This test did not test that. It searched "plan a" against "plan a review" — which "plan"
        // alone satisfies, so dropping the one-character token from the pattern ENTIRELY left it green
        // (mutation-verified by the reviewer). A real pin needs the one-character token to be the only
        // thing that can discriminate: a bare "a" against a corpus where one message has the standalone
        // word and another does not.
        let s = try MailStore()
        try await s.upsertLabels([Label(id: "INBOX", name: "Inbox", type: "system")])
        try await s.upsertThreads([Thread(id: "T1"), Thread(id: "T2")])
        try await s.upsertMessages([
            Message(id: "M1", threadId: "T1", sender: "zeta@qq.example", subject: "plan a review",
                    internalDate: Date(timeIntervalSince1970: 1)),
            Message(id: "M2", threadId: "T2", sender: "zeta@qq.example", subject: "alpha bravo",
                    internalDate: Date(timeIntervalSince1970: 2)),
        ])

        let hits = try await s.searchLocal("a", accounts: [Account.migratedID])

        XCTAssertEqual(hits.map(\.id), ["M1"],
                       "a one-letter word must match itself — and must NOT prefix-match 'alpha'")
    }
}
