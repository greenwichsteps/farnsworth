import XCTest
@testable import FarnsworthUI

/// The non-threaded mode preference (GRE-448 §5.1).
final class ListModeTests: XCTestCase {
    func testTheStorageKeyIsPinned() {
        // The key IS the contract with every user's stored choice: renaming it silently resets them all
        // to threaded.
        XCTAssertEqual(ListMode.storageKey, "organizeByConversation")
    }

    func testTheStoredBoolMapsToAModeAndDefaultsToConversations() {
        XCTAssertEqual(ListMode(organizeByConversation: true), .conversations)
        XCTAssertEqual(ListMode(organizeByConversation: false), .messages)
        XCTAssertEqual(ListMode(organizeByConversation: ListMode.organizeByConversationDefault), .conversations,
                       "threaded unless the user turns it off")
    }

    func testTheEmptyPanePromptFollowsTheMode() {
        // Fails if either mode's wording changes without the reading pane following.
        XCTAssertEqual(ListMode.conversations.readingPanePrompt, "Select a conversation")
        XCTAssertEqual(ListMode.messages.readingPanePrompt, "Select a message")
    }
}
