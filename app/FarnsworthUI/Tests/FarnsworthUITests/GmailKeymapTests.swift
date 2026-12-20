import XCTest
import AppKit
@testable import FarnsworthUI

final class GmailKeymapTests: XCTestCase {
    private func act(_ chars: String, base: String? = nil, _ mods: NSEvent.ModifierFlags = [],
                     repeat r: Bool = false) -> KeyAction? {
        GmailKeymap.action(characters: chars, charactersIgnoringModifiers: base ?? chars,
                           modifiers: mods, isARepeat: r)
    }

    /// Every row of the design's table, as a US keyboard types it.
    func testEveryBindingOnAUSKeyboard() {
        XCTAssertEqual(act("c"), .compose)
        XCTAssertEqual(act("r"), .reply)
        XCTAssertEqual(act("a"), .replyAll)
        XCTAssertEqual(act("f"), .forward)
        XCTAssertEqual(act("e"), .archive)
        XCTAssertEqual(act("#", base: "#", .shift), .trash)      // Shift-3
        XCTAssertEqual(act("!", base: "!", .shift), .spam)       // Shift-1
        XCTAssertEqual(act("s"), .toggleStar)
        XCTAssertEqual(act("I", base: "I", .shift), .markRead)
        XCTAssertEqual(act("U", base: "U", .shift), .markUnread)
        XCTAssertEqual(act("+", base: "+", .shift), .markImportant)
        XCTAssertEqual(act("="), .markImportant)
        XCTAssertEqual(act("-"), .markNotImportant)
        XCTAssertEqual(act("v"), .moveTo)
        XCTAssertEqual(act("/"), .search)
        XCTAssertEqual(act("j"), .next)
        XCTAssertEqual(act("k"), .previous)
        XCTAssertEqual(act("u"), .backToList)
        XCTAssertEqual(act(";"), .expandAll)
        XCTAssertEqual(act(":", base: ":", .shift), .collapseAll)
        XCTAssertEqual(act("z"), .undo)
        XCTAssertEqual(act("?", base: "?", .shift), .showShortcuts)
    }

    /// `binding(for:)` answers "does this key have a shortcut", repeat or not, so the router can
    /// swallow the auto-repeats of a held `e` that `action(for:)` deliberately refuses.
    func testBindingIgnoresRepeat() throws {
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 10, height: 10), styleMask: [.titled],
                              backing: .buffered, defer: false)
        func event(_ c: String, repeat r: Bool) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                           windowNumber: window.windowNumber, context: nil, characters: c,
                                           charactersIgnoringModifiers: c, isARepeat: r, keyCode: 0))
        }
        let held = try event("e", repeat: true)
        XCTAssertNil(GmailKeymap.action(for: held), "the repeat itself does not act")
        XCTAssertEqual(GmailKeymap.binding(for: held), .archive, "but it is still bound")
        XCTAssertNil(GmailKeymap.binding(for: try event("x", repeat: false)))
    }

    /// Every action has a key and one help row; `+` and `=` share the important row.
    func testEveryActionHasAHelpRow() {
        XCTAssertEqual(Set(GmailKeymap.helpRows.map(\.action)), Set(KeyAction.allCases))
        XCTAssertEqual(GmailKeymap.helpRows.first { $0.action == .markImportant }?.keys, "+ or =")
    }

    /// Shift turns a letter into a different binding, or into nothing.
    func testShiftMattersForLetters() {
        XCTAssertNil(act("E", base: "E", .shift), "⇧E is not archive")
        XCTAssertNil(act("i"), "plain i is unbound; mark read is ⇧I")
        XCTAssertEqual(act("u"), .backToList)
        XCTAssertEqual(act("U", base: "U", .shift), .markUnread)
    }

    /// Caps Lock on: `e` still archives, and Caps Lock alone never reads as Shift.
    func testCapsLockIsIgnored() {
        XCTAssertEqual(act("E", base: "E", .capsLock), .archive)
        XCTAssertNil(act("I", base: "I", .capsLock), "Caps Lock is not Shift")
    }

    /// ⌘, ⌥, ⌃ and fn keys always belong to the menus or the system.
    func testAnyOtherModifierNeverMatches() {
        for mod: NSEvent.ModifierFlags in [.command, .option, .control, .function, [.shift, .command]] {
            XCTAssertNil(act("e", base: "e", mod), "\(mod)")
        }
    }

    /// German layout: `#` and `+` are keys of their own, typed with no Shift.
    func testSymbolsMatchTheProducedCharacterWhateverTheShift() {
        XCTAssertEqual(act("#", base: "#", []), .trash)
        XCTAssertEqual(act("+", base: "+", []), .markImportant)
    }

    /// Holding `e` must archive one conversation, not twenty.
    func testOnlyJAndKRepeat() {
        XCTAssertEqual(act("j", repeat: true), .next)
        XCTAssertEqual(act("k", repeat: true), .previous)
        for key in ["e", "c", "r", "s", "z"] { XCTAssertNil(act(key, repeat: true), key) }
        XCTAssertNil(act("#", base: "#", .shift, repeat: true))
    }

    func testUnboundKeysAndOddInputMatchNothing() {
        XCTAssertNil(act("x"))
        XCTAssertNil(act("m"), "Mute is not built")
        XCTAssertNil(act("b"), "Snooze is not built")
        XCTAssertNil(act("l"), "Label as waits for a label picker")
        XCTAssertNil(act("ab"))
        XCTAssertNil(act(""))
        XCTAssertNil(GmailKeymap.action(characters: nil, charactersIgnoringModifiers: nil,
                                        modifiers: [], isARepeat: false))
    }

    // MARK: Reserved: Gmail keys we do not implement (final review, finding 2)

    private func reserved(_ chars: String, base: String? = nil, _ mods: NSEvent.ModifierFlags = []) -> Bool {
        GmailKeymap.isReserved(characters: chars, charactersIgnoringModifiers: base ?? chars, modifiers: mods)
    }

    func testGmailKeysWeDoNotImplementAreReserved() {
        for k in ["x", "m", "b", "l", "g", "o", "n", "p", "d", "q", "y", "[", "]", ".", ",", "`"] {
            XCTAssertTrue(reserved(k), k)
            XCTAssertNil(act(k), "\(k) is reserved, not bound")
        }
        for k in ["*", "_", "~"] { XCTAssertTrue(reserved(k, .shift), k) }
        for k in ["R", "A", "F", "N", "T"] { XCTAssertTrue(reserved(k, .shift), "⇧\(k)") }
        XCTAssertTrue(reserved("X", base: "X", .capsLock), "Caps Lock x is still x")
    }

    /// No key is both: the router would otherwise swallow a bound key without acting.
    func testBoundKeysAreNotReserved() {
        for (k, mods) in [("c", []), ("r", []), ("a", []), ("f", []), ("e", []), ("#", .shift), ("!", .shift),
                          ("s", []), ("I", .shift), ("U", .shift), ("+", .shift), ("=", []), ("-", []),
                          ("v", []), ("/", []), ("j", []), ("k", []), ("u", []), (";", []), (":", .shift),
                          ("z", []), ("?", .shift)] as [(String, NSEvent.ModifierFlags)] {
            XCTAssertNotNil(act(k, mods), k)
            XCTAssertFalse(reserved(k, mods), "\(k) is bound, so not reserved")
        }
        for row in GmailKeymap.helpRows {
            XCTAssertFalse(["x", "m", "b", "l", "g", "*", "⇧R"].contains(row.keys), "reserved keys are not in the help window")
        }
    }

    /// Keys Gmail does not use either are neither, and go on to type-select as before.
    func testTrulyUnboundKeysAreNeither() {
        for k in ["w", "h", "i", "t", "1", "0"] {
            XCTAssertNil(act(k), k)
            XCTAssertFalse(reserved(k), k)
        }
        XCTAssertFalse(reserved("x", .command), "⌘X belongs to the menus")
        XCTAssertFalse(reserved("W", base: "W", .shift))
    }
}
