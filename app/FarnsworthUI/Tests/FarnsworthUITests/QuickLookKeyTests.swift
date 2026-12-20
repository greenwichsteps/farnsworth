import XCTest
@testable import FarnsworthUI

/// GRE-576: Space belongs to the attachment chip. The Gmail preset must neither bind nor swallow it, and
/// the router must not consider it from a non-list, non-email responder (a focused chip).
final class QuickLookKeyTests: XCTestCase {
    func testGmailKeymapNeitherBindsNorReservesSpace() {
        XCTAssertNil(GmailKeymap.action(characters: " ", charactersIgnoringModifiers: " ",
                                        modifiers: [], isARepeat: false))
        XCTAssertFalse(GmailKeymap.isReserved(characters: " ", charactersIgnoringModifiers: " ", modifiers: []))
    }

    func testRouterIgnoresKeysFromAFocusedChip() {
        XCTAssertFalse(KeyRouterGate.mayConsider(preset: .gmail, responder: .other, isModal: false, modifiers: []))
    }

    @MainActor func testChipResolvesToOtherResponder() {
        XCTAssertEqual(ResponderKind.classify(NSView(), pane: .list), .other)
    }
}
