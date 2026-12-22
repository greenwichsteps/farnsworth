import XCTest
import GRDB
@testable import MailStore

/// Recipient autocomplete's source: the addresses in one account's own mail (founder, 2026-09-29).
final class AddressBookTests: XCTestCase {
    private let a = Account.migratedID
    private let b = "second"

    private func store() async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertAccount(Account(id: b, email: "me@second.com", sortIndex: 1))
        for account in [a, b] {
            try await s.upsertLabels(["INBOX", "SENT", "DRAFT", "SPAM"].map {
                Label(id: $0, name: $0, type: "system", accountId: account)
            })
            try await s.upsertThreads([Thread(id: "t", accountId: account)])
        }
        return s
    }

    private var n = 0
    private func add(_ s: MailStore, account: String? = nil, from: String? = nil, to: String? = nil,
                     cc: String? = nil, label: String, day: Double) async throws {
        n += 1
        let account = account ?? a
        let id = "m\(n)"
        try await s.upsertMessages([Message(id: id, threadId: "t", sender: from, toRecipients: to, cc: cc,
                                            internalDate: Date(timeIntervalSince1970: day * 86_400),
                                            accountId: account)])
        try await s.upsertMessageLabels([MessageLabel(messageId: id, labelId: label, accountId: account)])
    }

    private func entry(_ book: [AddressBookEntry], _ email: String) -> AddressBookEntry? {
        book.first { $0.email.lowercased() == email.lowercased() }
    }

    func testSentMailCountsEveryRecipientOncePerMessage() async throws {
        let s = try await store()
        try await add(s, from: "me@first.com", to: "Ann Lee <ann@x.com>, bob@x.com", cc: "ann@x.com", label: "SENT", day: 1)
        try await add(s, from: "me@first.com", to: "ann@x.com", label: "SENT", day: 2)

        let book = try await s.addressBook(accountId: a)

        XCTAssertEqual(entry(book, "ann@x.com")?.sentCount, 2, "To and Cc of one message counted twice")
        XCTAssertEqual(entry(book, "ann@x.com")?.name, "Ann Lee")
        XCTAssertEqual(entry(book, "bob@x.com")?.sentCount, 1)
        XCTAssertEqual(entry(book, "ann@x.com")?.lastSeen, Date(timeIntervalSince1970: 2 * 86_400))
    }

    func testReceivedMailCountsItsSenderButNotSpamOrDrafts() async throws {
        let s = try await store()
        try await add(s, from: "Carol <carol@x.com>", to: "me@first.com", label: "INBOX", day: 1)
        try await add(s, from: "spammer@x.com", to: "me@first.com", label: "SPAM", day: 2)
        try await add(s, from: "me@first.com", to: "dave@x.com", label: "DRAFT", day: 3)

        let book = try await s.addressBook(accountId: a, excluding: ["me@first.com"])

        XCTAssertEqual(entry(book, "carol@x.com")?.receivedCount, 1)
        XCTAssertNil(entry(book, "spammer@x.com"), "a spam sender was suggested")
        XCTAssertNil(entry(book, "dave@x.com"), "an unsent draft's recipient counted as someone you wrote to")
    }

    func testYourOwnAddressesAreNeverSuggested() async throws {
        let s = try await store()
        try await add(s, from: "Me <ME@first.com>", to: "ann@x.com, me@first.com", label: "SENT", day: 1)
        try await add(s, from: "me@first.com", to: "me@first.com", label: "INBOX", day: 2)

        let book = try await s.addressBook(accountId: a, excluding: ["me@first.com"])

        XCTAssertEqual(book.map(\.email), ["ann@x.com"])
    }

    /// Two accounts at once, with different correspondents: one account's people must never be
    /// suggested in the other's compose.
    func testOnlyTheNamedAccountsMailCounts() async throws {
        let s = try await store()
        try await add(s, account: a, to: "work@x.com", label: "SENT", day: 1)
        try await add(s, account: b, to: "home@y.com", label: "SENT", day: 1)
        try await add(s, account: b, from: "friend@y.com", label: "INBOX", day: 2)

        let first = try await s.addressBook(accountId: a)
        let second = try await s.addressBook(accountId: b)

        XCTAssertEqual(first.map(\.email), ["work@x.com"])
        XCTAssertEqual(Set(second.map(\.email)), ["home@y.com", "friend@y.com"])
    }

    func testTheReadsAreBoundedToTheNewestMessages() async throws {
        let s = try await store()
        try await add(s, to: "old@x.com", label: "SENT", day: 1)
        try await add(s, to: "new@x.com", label: "SENT", day: 5)
        try await add(s, from: "oldsender@x.com", label: "INBOX", day: 1)
        try await add(s, from: "newsender@x.com", label: "INBOX", day: 5)

        let book = try await s.addressBook(accountId: a, sentLimit: 1, receivedLimit: 1)

        XCTAssertEqual(Set(book.map(\.email)), ["new@x.com", "newsender@x.com"])
    }

    /// Real-sized data, as the rules ask for any new read: 20,000 messages in the named account and
    /// 20,000 in another, a tenth of them sent. A catastrophe budget (the reads are bounded, so this
    /// should be tens of milliseconds); the measured time is printed for the record.
    func testTheAddressBookStaysFastOnALargeMailbox() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("farnsworth-book-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let s = try MailStore.onDisk(at: dir.appendingPathComponent("mail.sqlite"), queue: .ephemeral())
        try await s.upsertAccount(Account(id: b, email: "me@second.com", sortIndex: 1))
        for account in [a, b] {
            try await s.upsertLabels(["INBOX", "SENT"].map { Label(id: $0, name: $0, type: "system", accountId: account) })
            let threads = (0..<5_000).map { Thread(id: "t\($0)", accountId: account) }
            var messages: [Message] = [], links: [MessageLabel] = []
            for i in 0..<20_000 {
                let sent = i % 10 == 0
                messages.append(Message(id: "m\(i)", threadId: "t\(i / 4)",
                                        sender: sent ? "me@x.com" : "Person \(i % 400) <p\(i % 400)@x.com>",
                                        toRecipients: sent ? "Friend \(i % 150) <f\(i % 150)@x.com>, team@x.com" : "me@x.com",
                                        internalDate: Date(timeIntervalSince1970: Double(i)), accountId: account))
                links.append(MessageLabel(messageId: "m\(i)", labelId: sent ? "SENT" : "INBOX", accountId: account))
            }
            try await s.upsertThreads(threads)
            try await s.upsertMessages(messages)
            try await s.upsertMessageLabels(links)
        }

        let started = Date()
        let book = try await s.addressBook(accountId: a, excluding: ["me@x.com"])
        let took = Date().timeIntervalSince(started)
        print("addressBook over 40,000 messages: \(Int(took * 1000)) ms, \(book.count) addresses")

        XCTAssertLessThan(took, 2, "a bounded read took seconds: the plan has changed")
        // Sent messages are every tenth, so the friends they name are the 15 multiples of 10 under 150,
        // and the 400 "people" skip those same residues: 360. Plus team@x.com.
        XCTAssertEqual(book.count, 15 + 1 + 360)
    }

    /// The founder's shape (review, 2026-09-30): a big account and a small one whose mail is older, so
    /// the date walk for the small one crosses the whole big account first. Both plans are timed; the
    /// small-account plan must not be slower, and must give the same book.
    func testASmallAccountBesideABigOneIsReadFromItsOwnRows() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("farnsworth-book-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let s = try MailStore.onDisk(at: dir.appendingPathComponent("mail.sqlite"), queue: .ephemeral())
        try await s.upsertAccount(Account(id: b, email: "me@second.com", sortIndex: 1))
        for (account, count, base) in [(a, 60_000, 1_000_000.0), (b, 400, 0.0)] {
            try await s.upsertLabels([Label(id: "INBOX", name: "INBOX", type: "system", accountId: account)])
            try await s.upsertThreads((0..<(count / 4)).map { Thread(id: "t\($0)", accountId: account) })
            try await s.upsertMessages((0..<count).map { i in
                Message(id: "m\(i)", threadId: "t\(i / 4)", sender: "P <p\(i % 50)@\(account).com>",
                        internalDate: Date(timeIntervalSince1970: base + Double(i)), accountId: account)
            })
            try await s.upsertMessageLabels((0..<count).map {
                MessageLabel(messageId: "m\($0)", labelId: "INBOX", accountId: account)
            })
        }
        func time(_ small: Int) async throws -> (ms: Int, count: Int) {
            let started = Date()
            let book = try await s.addressBook(accountId: b, smallAccount: small)
            return (Int(Date().timeIntervalSince(started) * 1000), book.count)
        }
        let walk = try await time(0)
        let own = try await time(20_000)
        print("small account beside 60,000: date walk \(walk.ms) ms, own rows \(own.ms) ms")
        XCTAssertEqual(walk.count, own.count)
        // Two wall-clock readings: one stall on a CI runner during `own` would fail a strict comparison.
        // The plan tests below pin which index drives; this only catches a plan that is clearly slower.
        XCTAssertLessThanOrEqual(own.ms, walk.ms * 2 + 50, "the small-account plan is slower than the walk it replaces")
    }

    // MARK: plans (schema facts, so an empty store)

    private func plan(_ s: MailStore, _ sql: String, _ args: StatementArguments) async throws -> String {
        try await s.dbWriter.read { db in
            try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN \(sql)", arguments: args)
                .map { ($0["detail"] as String?) ?? "" }.joined(separator: " | ")
        }
    }

    func testSentReadStartsFromTheAccountsSentLabelNotTheMessageTable() async throws {
        let p = try await plan(try MailStore(), MailStore.sentRecipientsSQL, [a, 10])
        XCTAssertTrue(p.contains("message_label_on_labelId"), "plan: \(p)")
        XCTAssertFalse(p.contains("SCAN m"), "it walks every message; plan: \(p)")
    }

    func testASmallAccountsReceivedReadUsesItsOwnRows() async throws {
        let p = try await plan(try MailStore(), MailStore.receivedSendersSmallSQL, [a, 10])
        XCTAssertTrue(p.contains("message_on_accountId"), "plan: \(p)")
        XCTAssertFalse(p.contains("message_on_internalDate"), "it walks the whole store's date index; plan: \(p)")
    }

    /// Both received plans give the same book: which one runs is a cost decision, never a different
    /// answer.
    func testBothReceivedPlansAgree() async throws {
        let s = try await store()
        for i in 0..<30 {
            try await add(s, account: i % 3 == 0 ? b : a, from: "P\(i % 7) <p\(i % 7)@x.com>",
                          label: i % 5 == 0 ? "SPAM" : "INBOX", day: Double(i))
        }
        for account in [a, b] {
            let small = try await s.addressBook(accountId: account, receivedLimit: 4, smallAccount: .max)
            let large = try await s.addressBook(accountId: account, receivedLimit: 4, smallAccount: 0)
            XCTAssertEqual(Set(small.map(\.email)), Set(large.map(\.email)), account)
            XCTAssertEqual(small.map(\.receivedCount).reduce(0, +), large.map(\.receivedCount).reduce(0, +), account)
        }
    }

    /// The newest name wins across both reads, not whichever read runs first.
    func testTheNewestNameIsShownEvenWhenAnOlderSentHeaderHadOne() async throws {
        let s = try await store()
        try await add(s, to: "bob <bob@x.com>", label: "SENT", day: 1)
        try await add(s, from: "Robert Smith <bob@x.com>", label: "INBOX", day: 9)
        let book = try await s.addressBook(accountId: a)
        XCTAssertEqual(entry(book, "bob@x.com")?.name, "Robert Smith")
    }

    func testReceivedReadWalksTheDateIndexAndSortsNothing() async throws {
        let p = try await plan(try MailStore(), MailStore.receivedSendersSQL, [a, 10])
        XCTAssertTrue(p.contains("message_on_internalDate"), "plan: \(p)")
        XCTAssertFalse(p.contains("TEMP B-TREE"), "it sorts the account's mail; plan: \(p)")
    }
}
