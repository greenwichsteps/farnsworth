import XCTest
import MailStore
@testable import FarnsworthUI

/// GRE-582: every test here reads and writes its OWN defaults suite, never `UserDefaults.standard`.
/// Under `swift test` the standard domain is the test runner's, shared by every test process on the
/// Mac at once, so another suite running alongside could write or remove the key between this test's
/// write and its read (`testACoordinatorStartsFromTheStoredChoice` failed that way under load).
@MainActor
final class KeyboardPresetTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() async throws {
        suiteName = "KeyboardPresetTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suiteName)
    }

    /// Renaming the key would silently reset every user's choice.
    func testTheStoredKeyIsPinned() {
        XCTAssertEqual(KeyboardPreset.storageKey, "keyboardPreset")
    }

    func testMacIsTheDefault() {
        XCTAssertEqual(KeyboardPreset.stored(in: defaults), .mac)
    }

    func testAnUnknownStoredValueFallsBackToMac() {
        defaults.set("emacs", forKey: KeyboardPreset.storageKey)
        XCTAssertEqual(KeyboardPreset.stored(in: defaults), .mac)
    }

    /// Seeded from the defaults, so a key pressed before RootView's first push is judged right.
    func testACoordinatorStartsFromTheStoredChoice() throws {
        defaults.set(KeyboardPreset.gmail.rawValue, forKey: KeyboardPreset.storageKey)
        let c = MailboxCoordinator(store: try MailStore(), presetDefaults: defaults)
        XCTAssertEqual(c.keyboardPreset, .gmail)
    }

    func testTitles() {
        XCTAssertEqual(KeyboardPreset.mac.title, "Mac")
        XCTAssertEqual(KeyboardPreset.gmail.title, "Gmail")
    }

    /// The caption names keys as the help window shows them: lowercase (final review, Minor 7).
    func testTheCaptionUsesTheHelpWindowsLowercaseKeys() {
        XCTAssertEqual(KeyboardPreset.caption,
                       "Gmail adds single keys like e (archive) and j/k (next/previous) while the message list or an email has focus.")
        XCTAssertFalse(KeyboardPreset.caption.contains("\u{2014}"), "no em-dash")
    }
}
