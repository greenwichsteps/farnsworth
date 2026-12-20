import XCTest
@testable import FarnsworthUI

/// The fold rule (GRE-447 spec §6). Messages are oldest first; ids are "m0", "m1", …
final class ConversationLayoutTests: XCTestCase {
    private func layout(_ n: Int, expanded: Set<String> = [], unread: Set<String> = [],
                        revealed: Set<String> = []) -> [ConversationItem] {
        ConversationLayout.items(messageIDs: (0..<n).map { "m\($0)" },
                                 expanded: expanded, unread: unread, revealed: revealed)
    }

    func testThreadsOfOneToFourMessagesNeverFold() {
        // With 4, only m1 is unprotected, and a run of one never folds. The founder's 4-message iPad
        // reference shows all four rows.
        for n in 1...4 {
            XCTAssertFalse(layout(n, expanded: ["m\(n - 1)"]).contains(where: \.isFold), "n=\(n)")
        }
    }

    func testAFiveMessageThreadFoldsTheTwoInTheMiddle() {
        XCTAssertEqual(layout(5, expanded: ["m4"]),
                       [.collapsed("m0"), .fold(["m1", "m2"]), .collapsed("m3"), .expanded("m4")])
    }

    func testTheFirstAndLastTwoAreNeverFolded() {
        XCTAssertEqual(layout(9, expanded: ["m8"]),
                       [.collapsed("m0"), .fold(["m1", "m2", "m3", "m4", "m5", "m6"]),
                        .collapsed("m7"), .expanded("m8")])
    }

    func testAnOpenMessageSplitsARun() {
        XCTAssertEqual(layout(9, expanded: ["m4", "m8"]),
                       [.collapsed("m0"), .fold(["m1", "m2", "m3"]), .expanded("m4"),
                        .fold(["m5", "m6"]), .collapsed("m7"), .expanded("m8")])
    }

    func testAnUnreadMessageSplitsARunAndStaysVisible() {
        // Unread mail is never hidden behind a count, even if the user collapsed it.
        XCTAssertEqual(layout(7, expanded: ["m6"], unread: ["m3"]),
                       [.collapsed("m0"), .fold(["m1", "m2"]), .collapsed("m3"),
                        .collapsed("m4"), .collapsed("m5"), .expanded("m6")])
    }

    func testARunOfOneStaysCollapsed() {
        XCTAssertEqual(layout(6, expanded: ["m2", "m5"]),
                       [.collapsed("m0"), .collapsed("m1"), .expanded("m2"),
                        .collapsed("m3"), .collapsed("m4"), .expanded("m5")])
    }

    func testRevealedMessagesAreNotFolded() {
        XCTAssertEqual(layout(5, expanded: ["m4"], revealed: ["m1", "m2"]),
                       [.collapsed("m0"), .collapsed("m1"), .collapsed("m2"),
                        .collapsed("m3"), .expanded("m4")])
    }

    func testAFoldsIdentityIsItsFirstMessage() {
        // SwiftUI identity: stable while the fold exists, and never equal to a message id.
        XCTAssertEqual(ConversationItem.fold(["m1", "m2"]).id, "fold:m1")
        XCTAssertEqual(ConversationItem.expanded("m1").id, "m1")
    }
}
