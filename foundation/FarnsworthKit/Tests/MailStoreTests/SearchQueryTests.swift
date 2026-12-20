import XCTest
@testable import MailStore

/// GRE-202: Gmail's search syntax, parsed. Until this existed `searchLocal` tokenised the whole
/// query into FTS terms, so `from:lee invoice` looked for messages containing the word "from".
final class SearchQueryTests: XCTestCase {
    func testPlainWordsAreFreeText() {
        let q = SearchQuery.parse("quarterly report")
        XCTAssertEqual(q.text, ["quarterly", "report"])
        XCTAssertTrue(q.from.isEmpty)
    }

    func testTheOperatorsTheStoreCanAnswer() {
        let q = SearchQuery.parse("from:lee@x.com to:bob subject:invoice label:Mercury")
        XCTAssertEqual(q.from, ["lee@x.com"])
        XCTAssertEqual(q.to, ["bob"])
        XCTAssertEqual(q.subject, ["invoice"])
        XCTAssertEqual(q.labels, ["Mercury"])
        XCTAssertTrue(q.text.isEmpty, "an operator must not leak into the free text as well")
    }

    /// Gmail treats `in:` and `label:` as the same question for a user label, and users type both.
    func testInIsTheSameQuestionAsLabel() {
        XCTAssertEqual(SearchQuery.parse("in:Mercury").labels, ["Mercury"])
    }

    func testTheFlagOperators() {
        let q = SearchQuery.parse("is:unread is:starred has:attachment is:important")
        XCTAssertTrue(q.isUnread)
        XCTAssertTrue(q.isStarred)
        XCTAssertTrue(q.hasAttachment)
        XCTAssertTrue(q.isImportant)
        XCTAssertFalse(q.isRead)
    }

    func testOperatorsAndWordsMix() {
        let q = SearchQuery.parse("from:lee invoice is:unread")
        XCTAssertEqual(q.from, ["lee"])
        XCTAssertEqual(q.text, ["invoice"])
        XCTAssertTrue(q.isUnread)
    }

    // MARK: quoting

    func testAQuotedRunIsOnePhrase() {
        let q = SearchQuery.parse("\"quarterly report\"")
        XCTAssertEqual(q.phrases, ["quarterly report"])
        XCTAssertTrue(q.text.isEmpty)
    }

    /// The quote opens MID-token, which is why tokenising tracks quoting per character rather than
    /// testing whether a token starts with one.
    func testAnOperatorValueCanBeQuoted() {
        let q = SearchQuery.parse("subject:\"quarterly report\"")
        XCTAssertEqual(q.subject, ["quarterly report"])
        XCTAssertTrue(q.phrases.isEmpty)
    }

    /// A colon inside a QUOTED run is text, not an operator. Otherwise searching for a literal
    /// `"note: see below"` would be read as a `note:` operator.
    func testAColonInsideQuotesIsNotAnOperator() {
        let q = SearchQuery.parse("\"note: see below\"")
        XCTAssertEqual(q.phrases, ["note: see below"])
        XCTAssertTrue(q.subject.isEmpty)
    }

    // MARK: negation

    func testAMinusExcludesAWord() {
        let q = SearchQuery.parse("invoice -draft")
        XCTAssertEqual(q.text, ["invoice"])
        XCTAssertEqual(q.excluded, ["draft"])
    }

    /// A lone hyphen is a word, not a negation of nothing.
    func testABareHyphenIsText() {
        XCTAssertEqual(SearchQuery.parse("-").text, ["-"])
    }

    // MARK: the safe direction

    /// The rule that makes an incomplete parser acceptable: anything unrecognised stays in the free
    /// text, so it still reaches Gmail verbatim and the LOCAL half merely fails to narrow. Broader,
    /// never wrong.
    func testAnUnknownOperatorStaysFreeTextRatherThanBeingDropped() {
        let q = SearchQuery.parse("filename:report.pdf")
        XCTAssertEqual(q.text, ["filename:report.pdf"])
    }

    func testAnUnknownIsValueStaysFreeText() {
        let q = SearchQuery.parse("is:snoozed")
        XCTAssertEqual(q.text, ["is:snoozed"])
        XCTAssertFalse(q.isUnread)
    }

    func testAnOperatorWithNoValueIsJustText() {
        XCTAssertEqual(SearchQuery.parse("from:").text, ["from:"])
    }

    // MARK: shape

    func testOperatorNamesAreCaseInsensitive() {
        let q = SearchQuery.parse("From:lee IS:UNREAD")
        XCTAssertEqual(q.from, ["lee"])
        XCTAssertTrue(q.isUnread)
    }

    func testEmptinessAndFreeTextAreDistinguishable() {
        XCTAssertTrue(SearchQuery.parse("").isEmpty)
        XCTAssertTrue(SearchQuery.parse("   ").isEmpty)

        let flagsOnly = SearchQuery.parse("is:unread")
        XCTAssertFalse(flagsOnly.isEmpty)
        XCTAssertFalse(flagsOnly.hasFreeText, "there is nothing for FTS to match")

        XCTAssertTrue(SearchQuery.parse("invoice").hasFreeText)
    }

    func testRepeatedOperatorsAreAllKept() {
        XCTAssertEqual(SearchQuery.parse("from:a from:b").from, ["a", "b"])
    }
}

/// The operators actually narrowing a real store (GRE-202). Before this, `from:lee invoice` looked
/// for messages containing the word "from".
final class SearchOperatorTests: XCTestCase {
    private func store() async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertLabels([Label(id: "UNREAD", name: "Unread", type: "system"),
                                  Label(id: "STARRED", name: "Starred", type: "system"),
                                  Label(id: "L1", name: "Mercury", type: "user")])
        try await s.upsertThreads([Thread(id: "T1"), Thread(id: "T2"), Thread(id: "T3")])
        try await s.upsertMessages([
            Message(id: "m1", threadId: "T1", sender: "Lee Wang <lee@x.com>",
                    toRecipients: "bob@y.com", subject: "Quarterly invoice",
                    snippet: "the invoice is attached", internalDate: Date(timeIntervalSince1970: 3),
                    hasAttachments: true),
            Message(id: "m2", threadId: "T2", sender: "Bob <bob@y.com>",
                    toRecipients: "lee@x.com", subject: "Lunch",
                    snippet: "invoice nowhere near this", internalDate: Date(timeIntervalSince1970: 2)),
            Message(id: "m3", threadId: "T3", sender: "Carol <carol@z.com>",
                    toRecipients: "lee@x.com", subject: "Draft invoice",
                    snippet: "a draft", internalDate: Date(timeIntervalSince1970: 1)),
        ])
        try await s.upsertMessageLabels([MessageLabel(messageId: "m2", labelId: "UNREAD"),
                                         MessageLabel(messageId: "m1", labelId: "STARRED"),
                                         MessageLabel(messageId: "m1", labelId: "L1")])
        return s
    }

    private func ids(_ s: MailStore, _ q: String) async throws -> [String] {
        try await s.searchLocal(q, accounts: [Account.migratedID]).map(\.id)
    }

    /// The headline: an operator narrows instead of being matched as a word.
    func testFromNarrowsBySenderRatherThanMatchingTheWordFrom() async throws {
        let s = try await store()
        let found1 = try await ids(s, "from:lee invoice")
        XCTAssertEqual(found1, ["m1"])
        let found2 = try await ids(s, "invoice")
        XCTAssertEqual(found2, ["m1", "m2", "m3"], "unqualified still matches all")
    }

    func testSubjectAndToNarrowToTheirOwnColumns() async throws {
        let s = try await store()
        let found3 = try await ids(s, "subject:lunch")
        XCTAssertEqual(found3, ["m2"])
        let found4 = try await ids(s, "to:bob")
        XCTAssertEqual(found4, ["m1"])
    }

    /// A query of nothing but operators used to match nothing, because every word went to FTS.
    func testAQueryOfOnlyOperatorsStillAnswers() async throws {
        let s = try await store()
        let found5 = try await ids(s, "is:unread")
        XCTAssertEqual(found5, ["m2"])
        let found6 = try await ids(s, "is:starred")
        XCTAssertEqual(found6, ["m1"])
        let found7 = try await ids(s, "has:attachment")
        XCTAssertEqual(found7, ["m1"])
        let found8 = try await ids(s, "label:Mercury")
        XCTAssertEqual(found8, ["m1"])
    }

    /// `is:read` is the ABSENCE of UNREAD, not a label of its own.
    func testIsReadIsTheAbsenceOfUnread() async throws {
        let s = try await store()
        let found9 = try await ids(s, "is:read")
        XCTAssertEqual(found9, ["m1", "m3"])
    }

    /// By NAME and case-insensitively, matching Gmail: nobody knows a label's id.
    func testLabelIsMatchedByNameCaseInsensitively() async throws {
        let s = try await store()
        let found10 = try await ids(s, "label:mercury")
        XCTAssertEqual(found10, ["m1"])
        let found11 = try await ids(s, "in:MERCURY")
        XCTAssertEqual(found11, ["m1"])
    }

    func testOperatorsAreAndedTogether() async throws {
        let s = try await store()
        let found12 = try await ids(s, "from:lee is:starred")
        XCTAssertEqual(found12, ["m1"])
        let none = try await ids(s, "from:lee is:unread")
        XCTAssertTrue(none.isEmpty)
    }

    func testNegationRemovesMatches() async throws {
        let s = try await store()
        let found13 = try await ids(s, "invoice -draft")
        XCTAssertEqual(found13, ["m1", "m2"])
    }

    /// The newest-first ordering the whole list depends on survives the rewrite.
    func testResultsStayNewestFirst() async throws {
        let s = try await store()
        let found14 = try await ids(s, "invoice")
        XCTAssertEqual(found14, ["m1", "m2", "m3"])
    }

    /// A `%` typed into an operator is a character the user means literally, not a wildcard they did
    /// not ask for.
    func testLikeWildcardsTypedByTheUserAreLiteral() async throws {
        let s = try await store()
        let percent = try await ids(s, "from:%")
        XCTAssertTrue(percent.isEmpty, "a bare % matched everything")
        let underscore = try await ids(s, "subject:_unch")
        XCTAssertTrue(underscore.isEmpty)
    }

    func testAnEmptyOrPunctuationOnlyQueryFindsNothing() async throws {
        let s = try await store()
        for query in ["", "   ", "!!!"] {
            let found = try await ids(s, query)
            XCTAssertTrue(found.isEmpty, "\(query.debugDescription) matched \(found)")
        }
    }
}

/// `label:` resolves an id as well as a name (GRE-202's scope half).
final class SearchLabelByIDTests: XCTestCase {
    func testALabelMatchesByIdAsWellAsByName() async throws {
        let s = try MailStore()
        try await s.upsertLabels([Label(id: "INBOX", name: "Inbox", type: "system"),
                                  Label(id: "Label_7", name: "Mercury", type: "user")])
        try await s.upsertThreads([Thread(id: "T")])
        try await s.upsertMessages([Message(id: "m1", threadId: "T", sender: "a@x.com",
                                            subject: "hello",
                                            internalDate: Date(timeIntervalSince1970: 1))])
        try await s.upsertMessageLabels([MessageLabel(messageId: "m1", labelId: "INBOX"),
                                         MessageLabel(messageId: "m1", labelId: "Label_7")])

        // Gmail's own syntax is `in:inbox`, and the scope builds its predicate from the sidebar
        // item's ID, so scoping to a mailbox and typing its name must be the same query.
        for query in ["in:inbox", "label:Inbox", "label:INBOX", "label:Label_7", "label:mercury"] {
            let found = try await s.searchLocal(query, accounts: [Account.migratedID])
            XCTAssertEqual(found.map(\.id), ["m1"], query)
        }
        let miss = try await s.searchLocal("label:Nope", accounts: [Account.migratedID])
        XCTAssertTrue(miss.isEmpty)
    }
}
