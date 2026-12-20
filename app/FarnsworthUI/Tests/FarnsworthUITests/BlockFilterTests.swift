import XCTest
@testable import FarnsworthUI

/// GRE-577: which of the user's Gmail filters is a block. Unblock deletes exactly these, so every near
/// miss below must read as an ordinary filter that Farnsworth never touches.
final class BlockFilterTests: XCTestCase {
    let acct = "a"

    func testTheSpecBlockBuildsIsRecognisedAsABlockOfThatAddress() {
        let spec = BlockFilter.spec(blocking: "Spammer@Example.com", accountId: acct)
        XCTAssertEqual(spec.from, "spammer@example.com")
        XCTAssertEqual(spec.addLabelIds, ["TRASH"])
        XCTAssertEqual(spec.removeLabelIds, [])
        XCTAssertEqual(spec.accountId, acct)
        XCTAssertNil(spec.id)
        XCTAssertTrue(spec.isComplete)
        XCTAssertEqual(BlockFilter.address(of: spec), "spammer@example.com")
    }

    func testRecognitionIgnoresCaseAndSurroundingSpace() {
        let spec = MailFilterSpec(accountId: acct, id: "f", from: "  Bob@X.com ",
                                  addLabelIds: ["TRASH"])
        XCTAssertEqual(BlockFilter.address(of: spec), "bob@x.com")
    }

    func testEveryNearMissIsAnOrdinaryFilter() {
        let base = MailFilterSpec(accountId: acct, id: "f", from: "bob@x.com",
                                  addLabelIds: ["TRASH"])
        XCTAssertNotNil(BlockFilter.address(of: base))
        var cases: [(String, MailFilterSpec)] = []
        func with(_ name: String, _ change: (inout MailFilterSpec) -> Void) {
            var s = base; change(&s); cases.append((name, s))
        }
        with("to") { $0.to = "me@y.com" }
        with("subject") { $0.subject = "hi" }
        with("has words") { $0.hasWords = "sale" }
        with("doesn't have") { $0.doesNotHave = "x" }
        with("attachment") { $0.hasAttachment = true }
        with("size") { $0.size = 100; $0.sizeComparison = "larger" }
        with("exclude chats") { $0.excludeChats = true }
        with("extra add") { $0.addLabelIds = ["TRASH", "Label_1"] }
        with("spam instead") { $0.addLabelIds = ["SPAM"] }
        with("no trash") { $0.addLabelIds = [] }
        with("extra remove") { $0.removeLabelIds = ["INBOX", "UNREAD"] }
        with("another removal") { $0.removeLabelIds = ["UNREAD"] }
        with("forward") { $0.forward = "f@y.com" }
        with("unmodelled action") { $0.unreproducible = ["sendTemplate"] }
        with("OR") { $0.from = "bob@x.com OR eve@x.com" }
        with("space") { $0.from = "bob @x.com" }
        with("two addresses") { $0.from = "bob@x.com,eve@x.com" }
        with("braces") { $0.from = "{bob@x.com eve@x.com}" }
        with("parentheses") { $0.from = "(bob@x.com)" }
        with("quotes") { $0.from = "\"bob@x.com\"" }
        with("no at") { $0.from = "bob" }
        with("domain only") { $0.from = "@x.com" }
        with("empty") { $0.from = "" }
        for (name, spec) in cases {
            XCTAssertNil(BlockFilter.address(of: spec), "\(name) must not read as a block")
        }
    }

    /// Gmail web's "Delete it" with "Skip the Inbox" also ticked does the same as a block: it counts.
    func testTrashThatAlsoSkipsTheInboxIsABlock() {
        let spec = MailFilterSpec(accountId: acct, id: "f", from: "bob@x.com",
                                  addLabelIds: ["TRASH"], removeLabelIds: ["INBOX"])
        XCTAssertEqual(BlockFilter.address(of: spec), "bob@x.com")
    }

    /// "exclude chats: false" is how Gmail can echo an absent flag; it changes nothing.
    func testExcludeChatsFalseIsStillABlock() {
        let spec = MailFilterSpec(accountId: acct, id: "f", from: "bob@x.com",
                                  addLabelIds: ["TRASH"], excludeChats: false)
        XCTAssertEqual(BlockFilter.address(of: spec), "bob@x.com")
    }

    func testBlockableAddresses() {
        XCTAssertTrue(BlockFilter.isBlockableAddress("a@b.com"))
        XCTAssertTrue(BlockFilter.isBlockableAddress("first.last+tag@sub.example.co.uk"))
        XCTAssertTrue(BlockFilter.isBlockableAddress("News-Letter_1@Mail-1.Example.COM"), "case-insensitive")
        for bad in ["", "a", "a@", "@b.com", "a b@c.com", "a@b.com OR *", "a@b.com,c@d.com", "(a@b.com)",
                    "a@b@c.com", "a@b.com;", "{a@b.com}", "\"a\"@b.com", "a@b.com\n",
                    // The controller's security ruling: Gmail search syntax must never widen a block.
                    "a@b.com OR c@d.com", "-a@b.com", "a|b@c.com", "a@b.com {x}", "a?@b.com",
                    "a~b@c.com", ".a@b.com", "a.@b.com", "a..b@c.com", "a@-b.com", "a@b-.com",
                    "a@b", "a@b.c", "a@b.c0m", "a@b..com", "a*@b.com", "a@b.com|", "o'brien@b.com"] {
            XCTAssertFalse(BlockFilter.isBlockableAddress(bad), "\(bad.debugDescription) must not be blockable")
        }
    }
}
