import XCTest
@testable import MailStore

/// GRE-384: which tabs each account splits out of its Inbox. Pure, so every rule is pinned without SQL.
final class InboxSplitTests: XCTestCase {
    private func account(_ id: String, on: Bool, _ tabs: Set<MailCategory>) -> Account {
        var a = Account(id: id, email: "\(id)@x.com")
        a.categorizedInbox = on
        a.splitCategories = tabs
        return a
    }

    /// Off hides nothing whatever is ticked, and on with nothing ticked hides nothing either.
    func testOnlyAnAccountThatIsOnWithATickedTabSplitsItsInbox() {
        let split = InboxSplit(accounts: [account("a", on: true, [.social]),
                                          account("b", on: false, [.social]),
                                          account("c", on: true, [])])
        XCTAssertEqual(split.splitOut, ["a": [.social]])
        XCTAssertTrue(split.isSplit(in: ["a", "b"]))
        XCTAssertFalse(split.isSplit(in: ["b", "c"]))
    }

    func testTheTabRowsAreTheScopedUnionInGmailOrder() {
        let split = InboxSplit(accounts: [account("a", on: true, [.forums, .social]),
                                          account("b", on: true, [.promotions])])
        XCTAssertEqual(split.categories(in: ["a", "b"]), [.social, .promotions, .forums])
        XCTAssertEqual(split.categories(in: ["b"]), [.promotions])
        XCTAssertEqual(split.categories(in: []), [])
    }

    func testATabDrawsOnlyFromAccountsThatSplitIt() {
        let split = InboxSplit(accounts: [account("a", on: true, [.social]),
                                          account("b", on: false, [.social])])
        XCTAssertEqual(split.accounts(showing: .social, in: ["a", "b"]), ["a"])
        XCTAssertEqual(split.accounts(showing: .social, in: ["b"]), [])
        XCTAssertEqual(split.accounts(showing: .primary, in: ["a", "b"]), [])
    }
}
