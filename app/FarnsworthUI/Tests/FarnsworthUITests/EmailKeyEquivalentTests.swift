import XCTest
import AppKit
import WebKit
@testable import FarnsworthUI

/// Founder report, 2026-09-30: select text in an email, press ⌘R, and nothing happens. WKWebView's
/// `performKeyEquivalent` claims EVERY ⌘ key event while it is first responder, so the key never
/// reached the menu bar: Reply, Archive, New Message and every other shortcut were dead once you had
/// clicked or selected inside an email. The menu bar now goes first.
@MainActor
final class EmailKeyEquivalentTests: XCTestCase {
    private final class Target: NSObject {
        var fired: [String] = []
        @objc func reply(_ sender: Any?) { fired.append("reply") }
        @objc func archive(_ sender: Any?) { fired.append("archive") }
    }

    private var savedMenu: NSMenu?
    override func setUp() async throws { savedMenu = NSApplication.shared.mainMenu }
    override func tearDown() async throws { NSApplication.shared.mainMenu = savedMenu }

    private func key(_ chars: String, _ mods: NSEvent.ModifierFlags, in window: NSWindow) -> NSEvent {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: mods, timestamp: 0,
                         windowNumber: window.windowNumber, context: nil, characters: chars,
                         charactersIgnoringModifiers: chars, isARepeat: false, keyCode: 15)!
    }

    private func focusedEmail() -> (PaneScrollingWebView, NSWindow) {
        let web = PaneScrollingWebView(frame: NSRect(x: 0, y: 0, width: 300, height: 200),
                                       configuration: WKWebViewConfiguration())
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 200),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = web
        window.makeFirstResponder(web)
        return (web, window)
    }

    private func install(_ target: Target) {
        let bar = NSMenu()
        let top = NSMenuItem(title: "Message", action: nil, keyEquivalent: "")
        let menu = NSMenu(title: "Message")
        let reply = NSMenuItem(title: "Reply", action: #selector(Target.reply(_:)), keyEquivalent: "r")
        reply.keyEquivalentModifierMask = .command
        reply.target = target
        menu.addItem(reply)
        let archive = NSMenuItem(title: "Archive", action: #selector(Target.archive(_:)), keyEquivalent: "e")
        archive.keyEquivalentModifierMask = .command
        archive.target = target
        menu.addItem(archive)
        top.submenu = menu
        bar.addItem(top)
        NSApplication.shared.mainMenu = bar
    }

    func testAMenuShortcutReachesTheMenuWhileTheEmailHasFocus() {
        let target = Target()
        install(target)
        let (web, window) = focusedEmail()

        XCTAssertTrue(web.performKeyEquivalent(with: key("r", .command, in: window)))
        XCTAssertTrue(web.performKeyEquivalent(with: key("e", .command, in: window)))

        XCTAssertEqual(target.fired, ["reply", "archive"])
    }

    /// Review (2026-10-02): AppKit asks EVERY view in the window, not only the focused one, and an email
    /// view also sits in the compose window (the signature preview). Unfocused, it must leave Cmd keys
    /// alone, so the focused view and the window's own buttons get them first.
    func testAnUnfocusedEmailViewLeavesShortcutsAlone() {
        let target = Target()
        install(target)
        let (web, window) = focusedEmail()
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 50, height: 20))
        window.contentView?.addSubview(field)
        window.makeFirstResponder(field)

        _ = web.performKeyEquivalent(with: key("r", .command, in: window))

        XCTAssertEqual(target.fired, [], "an unfocused email view sent the shortcut to the menu")
    }

    /// A shortcut no menu item has is still the web view's to handle, as before.
    func testAShortcutNoMenuItemHasIsLeftToTheWebView() {
        let target = Target()
        install(target)
        let (web, window) = focusedEmail()

        _ = web.performKeyEquivalent(with: key("k", .command, in: window))

        XCTAssertEqual(target.fired, [])
    }
}
