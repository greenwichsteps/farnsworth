import XCTest
@testable import FarnsworthUI
import MailStore

/// Recipient autocomplete (founder, 2026-09-29, parity with other Mac mail apps): the rules, pure.
final class RecipientSuggestionsTests: XCTestCase {
    private func e(_ email: String, _ name: String? = nil, sent: Int = 0, received: Int = 0,
                   day: Double = 0) -> AddressBookEntry {
        AddressBookEntry(email: email, name: name, sentCount: sent, receivedCount: received,
                         lastSeen: Date(timeIntervalSince1970: day * 86_400))
    }

    private func titles(_ field: String, _ book: [AddressBookEntry]) -> [String] {
        RecipientSuggestions.suggestions(for: field, book: book).map(\.title)
    }

    func testTheStartOfAnAddressOrOfAnyWordOfTheNameMatches() {
        let book = [e("ann@x.com", "Ann Lee"), e("bob@x.com", "Bob Smith"), e("lee.k@y.com")]
        XCTAssertEqual(Set(titles("le", book)), ["Ann Lee", "lee.k@y.com"])
        XCTAssertEqual(titles("smi", book), ["Bob Smith"])
        XCTAssertEqual(titles("bob@", book), ["Bob Smith"])
        XCTAssertEqual(titles("nn", book), [], "the middle of a word is not a match")
    }

    /// Review 3-compose-send #6: the address typed exactly always comes first, however much more the
    /// user writes to a longer address it is a prefix of, so Tab or Return keeps it.
    func testTheAddressTypedExactlyComesFirst() {
        let book = [e("sam@acme.com.au", "Sam AU", sent: 40), e("sam@acme.com", "Sam", sent: 1)]
        XCTAssertEqual(titles("sam@acme.com", book), ["Sam", "Sam AU"])
    }

    func testPeopleYouWriteToComeBeforePeopleWhoWriteToYou() {
        let book = [e("news@a.com", "A News", received: 90, day: 9),
                    e("amy@a.com", "Amy", sent: 3, day: 1),
                    e("al@a.com", "Al", sent: 3, day: 5),
                    e("ada@a.com", "Ada", received: 2, day: 9)]
        XCTAssertEqual(titles("a", book), ["Al", "Amy", "A News", "Ada"],
                       "sent first, then received, then the more recent")
    }

    /// The completion is the WHOLE field: earlier addresses stay, including one whose quoted name
    /// holds a comma, and a separator is left for the next address.
    func testTheCompletionKeepsTheAddressesAlreadyTyped() throws {
        let book = [e("ann@x.com", "Ann Lee")]
        let s = try XCTUnwrap(RecipientSuggestions.suggestions(for: "\"Doe, John\" <j@x.com>, an", book: book).first)
        XCTAssertEqual(s.completion, "\"Doe, John\" <j@x.com>, Ann Lee <ann@x.com>, ")
        XCTAssertEqual(s.detail, "ann@x.com")
    }

    func testAFirstAddressCompletesOnItsOwn() throws {
        let s = try XCTUnwrap(RecipientSuggestions.suggestions(for: "an", book: [e("ann@x.com")]).first)
        XCTAssertEqual(s.completion, "ann@x.com, ")
        XCTAssertEqual(s.title, "ann@x.com")
        XCTAssertNil(s.detail)
    }

    func testAnAddressAlreadyInTheFieldIsNotOfferedAgain() {
        let book = [e("ann@x.com", "Ann"), e("andy@x.com", "Andy")]
        XCTAssertEqual(titles("Ann@X.com, an", book), ["Andy"])
    }

    func testNothingIsOfferedBeforeAnythingIsTypedOrForAFinishedAddress() {
        let book = [e("ann@x.com")]
        XCTAssertEqual(titles("", book), [])
        XCTAssertEqual(titles("bob@x.com, ", book), [], "a comma and a space start a new, empty address")
        XCTAssertEqual(titles("ann@x.com", book), [], "the address is typed in full already")
    }

    func testTheListIsCapped() {
        let book = (0..<20).map { e("a\($0)@x.com", sent: $0) }
        XCTAssertEqual(RecipientSuggestions.suggestions(for: "a", book: book).count, 6)
    }

    // MARK: contacts (GRE-381)

    private func c(_ address: String, _ name: String? = nil) -> ResolvedContact {
        ResolvedContact(address: address, name: name, photo: nil)
    }
    private func contactTitles(_ field: String, _ book: [AddressBookEntry], _ contacts: [ResolvedContact]) -> [String] {
        RecipientSuggestions.suggestions(for: field, book: book, contacts: contacts).map(\.title)
    }

    func testAContactNeverEmailedComesAfterEveryoneYouHaveWrittenTo() {
        let book = [e("sam@x.com", "Sam Heard", received: 40, day: 9), e("sal@x.com", "Sal Sent", sent: 1, day: 1)]
        XCTAssertEqual(contactTitles("sa", book, [c("sandy@x.com", "Sandy Contact")]),
                       ["Sal Sent", "Sam Heard", "Sandy Contact"])
    }

    func testAContactsNameReplacesAMissingOrMailOnlyName() {
        let book = [e("amy@x.com", nil, sent: 2), e("abe@x.com", "abe@mail", sent: 1)]
        let found = RecipientSuggestions.suggestions(for: "a", book: book,
                                                     contacts: [c("AMY@x.com", "Amy Adams"), c("abe@x.com", "Abe Ames")])
        XCTAssertEqual(found.map(\.title), ["Amy Adams", "Abe Ames"])
        XCTAssertEqual(found.map(\.detail), ["amy@x.com", "abe@x.com"])
        XCTAssertEqual(found.map(\.address), ["amy@x.com", "abe@x.com"])
    }

    func testAContactWithNoNameKeepsTheMailName() {
        XCTAssertEqual(contactTitles("a", [e("amy@x.com", "Amy M", sent: 1)], [c("amy@x.com", nil)]), ["Amy M"])
    }

    func testAContactIsMatchedByItsNameWordsToo() {
        XCTAssertEqual(contactTitles("lee", [], [c("a@x.com", "Ann Lee")]), ["Ann Lee"])
    }

    func testASingleExactMatchStillOffersNothingWithContacts() {
        XCTAssertEqual(contactTitles("ann@x.com", [], [c("ann@x.com", "Ann")]), [])
        XCTAssertEqual(contactTitles("ann@x.com", [e("ann@x.com", nil, sent: 1)], [c("ann@x.com", "Ann")]), [])
    }

    /// 20,000 directory contacts and a 3,000-entry book: a keystroke only filters the merged index.
    ///
    /// GRE-582: a single wall-clock run against a fixed 1 s budget failed once under load (1.18 s; an
    /// unloaded debug run takes about 0.3 s). Two changes, measured 2026-11-10:
    /// - Every timing is the FASTEST of three runs. Load from other test processes only adds time, so
    ///   one slow run is noise, while a real regression is slow every time.
    /// - The main check is RELATIVE: the 20 queries against a bare pass over the same index with the
    ///   same prefixes, timed in the same test, so load slows both. Normally about 1.4x; rebuilding the
    ///   index per keystroke measured 3.9x, so the limit is 2.5x. (A full sort of every match measured
    ///   1.6x, too close to tell apart; `testTopKEqualsAFullSortWithManyTies` pins its result instead.)
    /// The 1 s budget stays as a backstop for a slowdown that hits the floor pass as well.
    func testTwentyQueriesOnALargeMergedIndexAreFast() {
        let book = (0..<3000).map { e("w\($0)@x.com", "Written \($0)", sent: $0 % 7, received: $0 % 11, day: Double($0)) }
        let contacts = (0..<20_000).map { c("dir\($0)@corp.example.com", "Dir Person\($0) Smith") }
        let index = RecipientSuggestions.index(book: book, contacts: contacts)
        let prefixes = ["d", "di", "dir", "dir1", "dir12", "dir123", "p", "pe", "per", "pers", "perso",
                        "person", "sm", "smi", "smit", "smith", "w", "wr", "wri", "writ"]
        func fastestOfThree(_ body: () -> Void) -> Duration {
            (0..<3).map { _ in
                let started = ContinuousClock.now
                body()
                return started.duration(to: .now)
            }.min()!
        }
        var last: [RecipientSuggestion] = []
        let queries = fastestOfThree {
            for prefix in prefixes { last = RecipientSuggestions.suggestions(for: prefix, index: index) }
        }
        var matched = 0
        let floor = fastestOfThree {
            for prefix in prefixes {
                matched += index.items.reduce(0) { n, item in
                    n + (item.email.hasPrefix(prefix) || (item.name?.hasPrefix(prefix) ?? false)
                         || item.words.contains { $0.hasPrefix(prefix) } ? 1 : 0)
                }
            }
        }
        XCTAssertFalse(last.isEmpty)
        XCTAssertGreaterThan(matched, 0, "the floor pass matched nothing, so it measures nothing")
        XCTAssertLessThan(queries / floor, 2.5, "20 queries took \(queries), \(queries / floor)x a bare pass (\(floor))")
        // A backstop only; the ratio above is what catches a slowdown. 1 s failed at 1.06 s in a full-suite
        // run on a loaded machine (2026-11-11) while the ratio held, so it was measuring the machine.
        XCTAssertLessThan(queries, .milliseconds(2000), "20 queries took at best \(queries)")
    }

    /// The top-k selection is the first `limit` of a full sort by the same rules, ties included.
    func testTopKEqualsAFullSortWithManyTies() {
        struct LCG { var s: UInt64
            mutating func next(_ n: Int) -> Int { s = s &* 6364136223846793005 &+ 1442695040888963407; return Int((s >> 33) % UInt64(n)) } }
        var rng = LCG(s: 42)
        let names = ["Ann Lee", "Bob Ray", "Ann Lee", "Cy Moss", "Al Bee", nil]
        let book = (0..<2000).map { i in
            e("p\(rng.next(40))u\(i)@x.com", names[rng.next(names.count)], sent: rng.next(3), received: rng.next(3), day: Double(rng.next(4)))
        }
        let index = RecipientSuggestions.index(book: book)
        func oracle(_ typed: String, _ limit: Int) -> [String] {
            let hits = book.filter { en in
                if en.email.lowercased().hasPrefix(typed) { return true }
                guard let n = en.name?.lowercased() else { return false }
                return n.hasPrefix(typed) || n.split(whereSeparator: { $0 == " " || $0 == "-" || $0 == "." }).contains { $0.hasPrefix(typed) }
            }
            let sorted = hits.sorted { l, r in
                if l.sentCount != r.sentCount { return l.sentCount > r.sentCount }
                if l.receivedCount != r.receivedCount { return l.receivedCount > r.receivedCount }
                let ld = l.lastSeen ?? .distantPast, rd = r.lastSeen ?? .distantPast
                if ld != rd { return ld > rd }
                return l.email.lowercased() < r.email.lowercased()
            }
            return sorted.prefix(limit).map(\.email)
        }
        let alphabet = Array("abcpuxlr@1234")
        for _ in 0..<50 {
            let typed = String((0..<(1 + rng.next(3))).map { _ in alphabet[rng.next(alphabet.count)] })
            for limit in [1, 6, 20] {
                let got = RecipientSuggestions.suggestions(for: typed, index: index, limit: limit).map(\.address)
                XCTAssertEqual(got, oracle(typed, limit).map { $0.lowercased() }, "typed '\(typed)' limit \(limit)")
            }
        }
        XCTAssertFalse(RecipientSuggestions.suggestions(for: "p", index: index, limit: 20).isEmpty, "the fixture must match")
    }

    func testAddressesAlreadyInTheFieldAreNotOfferedFromContacts() {
        XCTAssertEqual(contactTitles("ann@x.com, a", [], [c("ann@x.com", "Ann"), c("al@x.com", "Al")]), ["Al"])
    }
}

/// The address book follows the SENDING account, with both accounts holding different correspondents:
/// one account, or two alike, cannot tell which account's book was read.
@MainActor
final class ComposeAddressBookTests: XCTestCase {
    private typealias F = MultiAccountComposeTests

    private func store() async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertAccount(Account(id: F.a, email: F.aEmail, sortIndex: 0))
        try await s.upsertAccount(Account(id: F.b, email: F.bEmail, sortIndex: 1))
        for (acct, own, friend) in [(F.a, F.aEmail, "work@x.com"), (F.b, F.bEmail, "home@y.com")] {
            try await s.upsertLabels([Label(id: "SENT", name: "SENT", type: "system", accountId: acct)])
            try await s.upsertThreads([Thread(id: "T", accountId: acct)])
            // Sent to a friend AND to yourself, so leaving your own address out is observable.
            try await s.upsertMessages([Message(id: "S", threadId: "T", sender: own,
                                                toRecipients: "\(friend), \(own)",
                                                internalDate: Date(timeIntervalSince1970: 1), accountId: acct)])
            try await s.upsertMessageLabels([MessageLabel(messageId: "S", labelId: "SENT", accountId: acct)])
        }
        return s
    }

    private func model(sendingFrom account: String, _ s: MailStore) async -> ComposeModel {
        await ComposeModel(intent: .new(to: "", accountId: account), store: s,
                           composing: F.RecordingComposing(), outbox: F.RecordingOutbox(),
                           sendAs: F.RecordingSendAs())
    }

    func testItReadsTheSendingAccountsPeopleAndNeverYourOwnAddress() async throws {
        let m = await model(sendingFrom: F.b, try await store())
        XCTAssertTrue(m.addressBook.isEmpty, "opening compose waited on the address book")

        await m.loadAddressBook()

        XCTAssertEqual(m.addressBook.map(\.email), ["home@y.com"])
    }

    /// The memo must not outlive the book it was computed from: a field typed before the book landed
    /// would otherwise go on offering nothing.
    func testSuggestionsFollowTheBookOnceItLands() async throws {
        let m = await model(sendingFrom: F.b, try await store())
        XCTAssertEqual(m.suggestions(for: "ho"), [], "nothing before the book is read")
        await m.loadAddressBook()
        XCTAssertEqual(m.suggestions(for: "ho").map(\.title), ["home@y.com"])
    }

    func testMovingFromToAnotherAccountSwapsTheBook() async throws {
        let m = await model(sendingFrom: F.b, try await store())
        await m.loadAddressBook()
        let aAddress = try XCTUnwrap(m.identityGroups.first { $0.accountId == F.a }?.identities.first)

        await m.selectIdentity(aAddress, accountId: F.a)
        for _ in 0..<2000 where m.addressBook.map(\.email) != ["work@x.com"] {
            try await Task.sleep(for: .milliseconds(1))
        }

        XCTAssertEqual(m.addressBook.map(\.email), ["work@x.com"], "the old account's people were still offered")
    }

    /// The sending account's contacts reach suggestions; another account's never do (GRE-381).
    func testSuggestionsIncludeTheSendingAccountsContactsOnly() async throws {
        let s = try await store()
        let asked = AskedAccounts()
        let m = await ComposeModel(intent: .new(to: "", accountId: F.b), store: s,
                                   composing: F.RecordingComposing(), outbox: F.RecordingOutbox(),
                                   sendAs: F.RecordingSendAs(),
                                   contactsForAccount: { account in
                                       await asked.add(account)
                                       return account == F.b
                                           ? [ResolvedContact(address: "hank@y.com", name: "Hank Home", photo: nil),
                                              ResolvedContact(address: F.bEmail, name: "Me Myself", photo: nil)]
                                           : [ResolvedContact(address: "wanda@x.com", name: "Wanda Work", photo: nil)]
                                   })
        XCTAssertEqual(m.suggestions(for: "hank"), [], "nothing before the load")
        await m.loadAddressBook()
        XCTAssertEqual(m.suggestions(for: "h").map(\.title), ["home@y.com", "Hank Home"], "written-to first")
        XCTAssertEqual(m.suggestions(for: "w"), [], "another account's contacts are never offered")
        XCTAssertEqual(m.suggestions(for: "me"), [], "your own address is never offered from contacts")
        let accounts = await asked.all
        XCTAssertEqual(accounts, [F.b])
    }

    private func aIdentity(_ m: ComposeModel) throws -> SendAsIdentity {
        try XCTUnwrap(m.identityGroups.first { $0.accountId == F.a }?.identities.first)
    }

    private func waitFor(_ what: String, _ ok: () -> Bool) async throws {
        for _ in 0..<3000 where !ok() { try await Task.sleep(for: .milliseconds(1)) }
        XCTAssertTrue(ok(), what)
    }

    /// A From move drops the account left behind's contacts at once, not when the new read lands.
    func testMovingFromClearsTheContactsAtOnce() async throws {
        let gate = Gate()
        let m = await ComposeModel(intent: .new(to: "", accountId: F.b), store: try await store(),
                                   composing: F.RecordingComposing(), outbox: F.RecordingOutbox(),
                                   sendAs: F.RecordingSendAs(),
                                   contactsForAccount: { account in
                                       if account == F.a { await gate.wait(); return [ResolvedContact(address: "wanda@x.com", name: "Wanda", photo: nil)] }
                                       return [ResolvedContact(address: "hank@y.com", name: "Hank", photo: nil)]
                                   })
        await m.loadAddressBook()
        XCTAssertEqual(m.contacts.map(\.address), ["hank@y.com"])
        XCTAssertEqual(m.suggestions(for: "hank").map(\.title), ["Hank"])

        await m.selectIdentity(try aIdentity(m), accountId: F.a)
        XCTAssertEqual(m.contacts, [], "the old account's contacts outlived the move")
        XCTAssertEqual(m.suggestions(for: "hank"), [])

        await gate.open()
        try await waitFor("the new account's contacts land") { m.contacts.map(\.address) == ["wanda@x.com"] }
    }

    /// A contacts read that finishes after a From move is for the account left behind: dropped.
    func testAContactReadLandingAfterAMoveIsDropped() async throws {
        let gate = Gate()
        let m = await ComposeModel(intent: .new(to: "", accountId: F.b), store: try await store(),
                                   composing: F.RecordingComposing(), outbox: F.RecordingOutbox(),
                                   sendAs: F.RecordingSendAs(),
                                   contactsForAccount: { account in
                                       if account == F.b { await gate.wait(); return [ResolvedContact(address: "hank@y.com", name: "Hank", photo: nil)] }
                                       return [ResolvedContact(address: "wanda@x.com", name: "Wanda", photo: nil)]
                                   })
        let slow = Task { await m.loadAddressBook() }
        // Only once b's read is under way is it the stale one.
        for _ in 0..<3000 where await !gate.hasWaiter { try await Task.sleep(for: .milliseconds(1)) }
        let reading = await gate.hasWaiter
        XCTAssertTrue(reading)
        await m.selectIdentity(try aIdentity(m), accountId: F.a)
        try await waitFor("the new account's contacts land") { m.contacts.map(\.address) == ["wanda@x.com"] }

        await gate.open()
        await slow.value
        XCTAssertEqual(m.contacts.map(\.address), ["wanda@x.com"], "the stale read replaced them")
        XCTAssertEqual(m.suggestions(for: "hank"), [], "the old account's contact was offered")
        XCTAssertEqual(m.suggestions(for: "wanda").map(\.title), ["Wanda"])
    }

    /// The book is offered before the contacts have come back.
    func testTheBookIsOfferedWhileContactsAreStillLoading() async throws {
        let gate = Gate()
        let m = await ComposeModel(intent: .new(to: "", accountId: F.b), store: try await store(),
                                   composing: F.RecordingComposing(), outbox: F.RecordingOutbox(),
                                   sendAs: F.RecordingSendAs(),
                                   contactsForAccount: { _ in await gate.wait(); return [] })
        let load = Task { await m.loadAddressBook() }
        try await waitFor("the book lands first") { m.suggestions(for: "ho").map(\.title) == ["home@y.com"] }
        await gate.open()
        await load.value
    }
}

private actor AskedAccounts {
    private(set) var all: [String] = []
    func add(_ a: String) { all.append(a) }
}

private actor Gate {
    private var isOpen = false
    private var waiting: [CheckedContinuation<Void, Never>] = []
    func wait() async { if isOpen { return }; await withCheckedContinuation { waiting.append($0) } }
    var hasWaiter: Bool { !waiting.isEmpty }
    func open() { isOpen = true; waiting.forEach { $0.resume() }; waiting = [] }
}
