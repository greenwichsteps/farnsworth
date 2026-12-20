import XCTest
@testable import FarnsworthUI

/// GRE-544: a draft in a conversation never expands (it opens the composer, GRE-468), so its collapsed
/// row says who it is for, the way an open message's header does.
final class DraftRecipientsLineTests: XCTestCase {
    private let jonah = Person(name: "Jonah Example", address: "jonah@x.com")
    private let bare = Person(name: "", address: "ops@x.com")

    func testToAndCcByNameFallingBackToTheAddress() {
        XCTAssertEqual(CollapsedMessageRow.draftRecipients(to: [jonah, bare], cc: []), "To: Jonah Example, ops@x.com")
        XCTAssertEqual(CollapsedMessageRow.draftRecipients(to: [jonah], cc: [bare]), "To: Jonah Example · Cc: ops@x.com")
        XCTAssertEqual(CollapsedMessageRow.draftRecipients(to: [], cc: [bare]), "Cc: ops@x.com")
    }

    /// A draft with no recipients yet says nothing, rather than an empty "To:".
    func testNoRecipientsNoLine() {
        XCTAssertNil(CollapsedMessageRow.draftRecipients(to: [], cc: []))
    }
}
