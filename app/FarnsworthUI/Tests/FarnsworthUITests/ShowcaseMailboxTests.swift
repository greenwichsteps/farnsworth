import XCTest
import MailStore
@testable import FarnsworthUI

/// The sample mailbox the site's screenshots are taken from (www/site-redesign-design.md). It must look
/// like a real, ordinary mailbox and contain nothing real: every address is at an example.* domain.
final class ShowcaseMailboxTests: XCTestCase {
    private func seeded() async throws -> MailStore {
        let store = try MailStore()
        try await ShowcaseMailbox.seed(into: store)
        return store
    }

    func testSeedsTwoAccountsWithMailInEveryCategory() async throws {
        let store = try await seeded()
        let ids = try await store.accounts().map(\.id)
        XCTAssertEqual(Set(ids), Set(ShowcaseMailbox.accountIDs))
        XCTAssertEqual(ShowcaseMailbox.accountIDs.count, 2)
        let first = ShowcaseMailbox.accountIDs[0]
        for category in ["CATEGORY_PERSONAL", "CATEGORY_SOCIAL", "CATEGORY_PROMOTIONS", "CATEGORY_UPDATES", "CATEGORY_FORUMS"] {
            let mail = try await store.messages(withLabel: category, accountId: first)
            XCTAssertFalse(mail.isEmpty, "\(category) is empty for \(first)")
        }
    }

    func testEveryAddressIsSampleData() async throws {
        let store = try await seeded()
        let sample = try NSRegularExpression(pattern: #"@example\.(com|org|net)$"#)
        func check(_ field: String?, _ what: String) {
            guard let field, !field.isEmpty else { return }
            // Header fields may hold "Name <addr>" lists; check every address in them.
            let addresses = field.split(separator: ",").map { part -> String in
                let s = part.trimmingCharacters(in: .whitespaces)
                if let lt = s.firstIndex(of: "<"), let gt = s.firstIndex(of: ">") { return String(s[s.index(after: lt)..<gt]) }
                return s
            }
            for a in addresses {
                let r = NSRange(a.startIndex..., in: a)
                XCTAssertNotNil(sample.firstMatch(in: a, range: r), "\(what) has a non-sample address: \(a)")
            }
        }
        for account in try await store.accounts() {
            check(account.email, "account \(account.id)")
            var seen = 0
            for label in ["INBOX", "SENT"] {
                for m in try await store.messages(withLabel: label, accountId: account.id) {
                    seen += 1
                    check(m.sender, "sender of \(m.id)")
                    check(m.toRecipients, "To of \(m.id)")
                    check(m.cc, "Cc of \(m.id)")
                }
            }
            let all = try await store.allMessageIDs(accountId: account.id).count
            XCTAssertEqual(seen, all, "\(account.id): every message must be in Inbox or Sent so this check reads it")
        }
    }

    func testHeroMessagesHaveBodies() async throws {
        let store = try await seeded()
        let first = ShowcaseMailbox.accountIDs[0]
        let inbox = try await store.messages(withLabel: "INBOX", accountId: first)
        XCTAssertGreaterThanOrEqual(inbox.count, 8, "the hero list needs a screenful of mail")
        for m in inbox {
            let body = try await store.body(messageID: m.id, accountId: first)
            XCTAssertNotNil(body?.html ?? body?.plain, "\(m.id) has no stored body")
        }
    }

    /// www/showcase-script.md: a fixed clock, so every shot reads as the same morning whenever it is taken.
    func testMailSitsAtAFixedTimeOfDay() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        let morning = calendar.date(from: DateComponents(year: 2027, month: 3, day: 4, hour: 10, minute: 5))!
        let evening = calendar.date(from: DateComponents(year: 2027, month: 3, day: 4, hour: 22, minute: 50))!
        for now in [morning, evening] {
            let today = ShowcaseMailbox.When.today(9, 32).date(relativeTo: now, calendar: calendar)
            XCTAssertEqual(calendar.dateComponents([.day, .hour, .minute], from: today), DateComponents(day: 4, hour: 9, minute: 32))
            let yesterday = ShowcaseMailbox.When.yesterday(18, 40).date(relativeTo: now, calendar: calendar)
            XCTAssertEqual(calendar.dateComponents([.day, .hour, .minute], from: yesterday), DateComponents(day: 3, hour: 18, minute: 40))
        }
    }

    /// Both accounts carry a nickname, so the picker reads "Personal" and "Work" (www/showcase-script.md).
    func testBothAccountsHaveNicknames() async throws {
        let store = try await seeded()
        let names = try await store.accounts().sorted { $0.sortIndex < $1.sortIndex }.map(\.nickname)
        XCTAssertEqual(names, ["Personal", "Work"])
    }

    /// The site's Automate terminal shows these two searches finding these two messages (www/web/index.html);
    /// they must really do so against the sample mailbox (final review, 2026-12-18).
    func testTheTerminalSearchesFindTheirMessages() async throws {
        let store = try await seeded()
        let all = Set(ShowcaseMailbox.accountIDs)
        let shipping = try await store.searchLocal("from:tracking@example.net", accounts: all).map(\.id)
        XCTAssertEqual(shipping, ["sc-p10"])
        let library = try await store.searchLocal("from:news@example.net", accounts: all).map(\.id)
        XCTAssertEqual(library, ["sc-p14"])
    }

    func testSeedIsIdempotent() async throws {
        let store = try await seeded()
        let first = ShowcaseMailbox.accountIDs[0]
        let before = try await store.allMessageIDs(accountId: first).count
        try await ShowcaseMailbox.seed(into: store)
        let after = try await store.allMessageIDs(accountId: first).count
        XCTAssertEqual(before, after)
    }
}

/// The showcase launch must never seed sample accounts into the real store (final review, 2026-11-23).
final class ShowcaseDirectoryTests: XCTestCase {
    private let real = URL(fileURLWithPath: "/Users/someone/Library/Application Support/Farnsworth", isDirectory: true)

    func testRefusesTheRealStoreDirectory() {
        XCTAssertFalse(ShowcaseMailbox.isSafeDirectory(real, realStoreDirectory: real))
    }

    func testRefusesAnythingInsideIt() {
        XCTAssertFalse(ShowcaseMailbox.isSafeDirectory(real.appendingPathComponent("showcase"), realStoreDirectory: real))
    }

    func testRefusesAPathThatOnlyResolvesInsideIt() {
        let sneaky = URL(fileURLWithPath: "/Users/someone/Library/Application Support/Other/../Farnsworth/x", isDirectory: true)
        XCTAssertFalse(ShowcaseMailbox.isSafeDirectory(sneaky, realStoreDirectory: real))
    }

    func testAllowsAScratchDirectory() {
        XCTAssertTrue(ShowcaseMailbox.isSafeDirectory(URL(fileURLWithPath: "/tmp/showcase", isDirectory: true), realStoreDirectory: real))
    }

    func testAllowsASiblingWhoseNameMerelyStartsTheSame() {
        let sibling = URL(fileURLWithPath: "/Users/someone/Library/Application Support/Farnsworth Showcase", isDirectory: true)
        XCTAssertTrue(ShowcaseMailbox.isSafeDirectory(sibling, realStoreDirectory: real))
    }
}
