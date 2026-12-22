import XCTest
import SwiftUI
import AppKit
import WebKit
import MailStore
@testable import FarnsworthUI

/// The router end to end, minus the monitor itself: `handle(_:)` is exactly what the monitor calls.
/// A headless window is never key, so these feed `handle` directly; the live check covers the monitor.
@MainActor
final class MailboxKeyRouterTests: XCTestCase {
    private func coordinator(_ label: String = "INBOX", n: Int = 4) async throws -> MailboxCoordinator {
        let s = try MailStore()
        try await s.upsertLabels([Label(id: label, name: label, type: "system")])
        for i in 1...n {
            try await s.upsertThreads([Thread(id: "t\(i)")])
            try await s.upsertMessages([Message(id: "m\(i)", threadId: "t\(i)", sender: "e\(i)@x.com",
                                                subject: "S\(i)", snippet: "hi",
                                                internalDate: Date(timeIntervalSince1970: TimeInterval(i)))])
            try await s.upsertMessageLabels([MessageLabel(messageId: "m\(i)", labelId: label)])
        }
        let c = MailboxCoordinator(store: s)
        await c.start()
        await c.select(item: .systemLabel(id: label, name: label.capitalized))
        c.keyboardPreset = .gmail
        return c
    }

    private func key(_ chars: String, _ mods: NSEvent.ModifierFlags = [], repeat r: Bool = false,
                     in window: NSWindow) -> NSEvent {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: mods, timestamp: 0,
                         windowNumber: window.windowNumber, context: nil, characters: chars,
                         charactersIgnoringModifiers: chars, isARepeat: r, keyCode: 0)!
    }

    /// The real list, table-backed, in a window, with its table first responder and the pane `.list`.
    private func hostedList(_ c: MailboxCoordinator) throws -> (NSWindow, NSTableView) {
        let host = NSHostingView(rootView: ListProbe(coordinator: c))
        host.frame = NSRect(x: 0, y: 0, width: 420, height: 400)
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        let table = try XCTUnwrap(Self.firstTable(in: host))
        window.makeFirstResponder(table)
        c.keyboardPane = .list
        return (window, table)
    }

    /// Waits for what the keys started: the router's last command, then the open of the next row it may
    /// cause. A fixed 250 ms sleep here failed on a slow CI runner. With no command, nothing to wait for.
    private func settle(_ router: MailboxKeyRouter? = nil, _ c: MailboxCoordinator? = nil) async {
        await router?.lastCommand?.value
        await c?.openSuccessorTask?.value
        await Task.yield()
    }

    // MARK: Review Focus 1: typing is never hijacked

    func testTypingInATextFieldIsNeverHijacked() async throws {
        let c = try await coordinator()
        await c.select(c.list.rows[0].id)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 100),
                              styleMask: [.titled], backing: .buffered, defer: false)
        let field = NSSearchField(frame: NSRect(x: 0, y: 0, width: 200, height: 24))
        window.contentView = field
        window.makeFirstResponder(field)
        c.keyboardPane = .list   // a stale mirror must not matter
        let router = MailboxKeyRouter(coordinator: c, window: window)
        let rows = c.list.rows.count, searches = c.searchFocusRequests
        for ch in ["e", "#", "j", "c", "/", "s"] {
            let event = key(ch, ch == "#" ? .shift : [], in: window)
            XCTAssertTrue(router.handle(event) === event, "'\(ch)' was taken from a text field")
        }
        await settle(router, c)
        XCTAssertEqual(c.list.rows.count, rows, "nothing archived or trashed")
        XCTAssertEqual(c.searchFocusRequests, searches)
        XCTAssertNil(c.composeIntent, "nothing composed")
    }

    // MARK: Command-Delete edits text while text is being edited (review 2026-12-18, 2 #1)

    private func commandDelete(in window: NSWindow, _ mods: NSEvent.ModifierFlags = .command) -> NSEvent {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: mods, timestamp: 0,
                         windowNumber: window.windowNumber, context: nil, characters: "\u{7F}",
                         charactersIgnoringModifiers: "\u{7F}", isARepeat: false, keyCode: 51)!
    }

    func testCommandDeleteInTheSearchFieldDeletesTextAndTrashesNothing() async throws {
        let c = try await coordinator()
        for preset in KeyboardPreset.allCases {
            c.keyboardPreset = preset
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 100),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            let field = NSSearchField(frame: NSRect(x: 0, y: 0, width: 200, height: 24))
            field.stringValue = "quarterly report"
            window.contentView = field
            window.makeFirstResponder(field)
            field.currentEditor()?.selectedRange = NSRange(location: 10, length: 0)
            let router = MailboxKeyRouter(coordinator: c, window: window)
            // Through the installed monitor, which AppKit runs before it offers the key to the menu.
            router.install()
            NSApplication.shared.sendEvent(commandDelete(in: window))
            router.uninstall()
            XCTAssertEqual(field.currentEditor()?.string, "report", "the text before the cursor goes")
        }
    }

    func testCommandDeleteOnTheListStillReachesMoveToTrash() async throws {
        let c = try await coordinator()
        let (window, _) = try hostedList(c)
        let router = MailboxKeyRouter(coordinator: c, window: window)
        let event = commandDelete(in: window)
        XCTAssertTrue(router.handle(event) === event)
    }

    /// Text that can be selected but not edited is reading, not typing: ⌘⌫ there means the mail.
    func testCommandDeleteInReadOnlyTextPassesOn() async throws {
        let c = try await coordinator()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 100),
                              styleMask: [.titled], backing: .buffered, defer: false)
        let text = NSTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 50))
        text.string = "read only"
        text.isEditable = false
        window.contentView = text
        window.makeFirstResponder(text)
        let router = MailboxKeyRouter(coordinator: c, window: window)
        let event = commandDelete(in: window)
        XCTAssertTrue(router.handle(event) === event)
        text.isEditable = true
        XCTAssertNil(router.handle(event), "editable text keeps it")
        let shifted = commandDelete(in: window, [.command, .shift])
        XCTAssertTrue(router.handle(shifted) === shifted, "only the plain ⌘⌫ is both")
    }

    /// Typing into a form field INSIDE an email (final review, finding 1): the web view stays first
    /// responder, so only WebKit's editable-focus signal tells the router this is typing.
    func testTypingIntoATextareaInsideAnEmailIsNeverHijacked() async throws {
        let c = try await coordinator()
        await c.select(c.list.rows[0].id)
        let f = EditableEmailFixture()
        defer { f.close() }
        await f.load("<p>Comments:</p><textarea id=t autofocus></textarea>")
        await f.focus(id: "t")   // as a click would; `autofocus` alone raced the load once in ~10 runs
        let tag = await f.activeTag()
        XCTAssertEqual(tag, "TEXTAREA", "focus did not land in the textarea")
        let reported = await f.waitForInputContext(true)
        XCTAssertTrue(reported, "WebKit never reported editable focus")
        c.keyboardPane = .list   // a stale mirror must not matter
        let router = MailboxKeyRouter(coordinator: c, window: f.window)
        let rows = c.list.rows.count, searches = c.searchFocusRequests
        for ch in ["e", "#", "!", "s", "r", "j", "/", "x"] {
            let event = key(ch, ["#", "!"].contains(ch) ? .shift : [], in: f.window)
            XCTAssertTrue(router.handle(event) === event, "'\(ch)' was taken from a textarea in an email")
        }
        await settle(router, c)
        XCTAssertEqual(c.list.rows.count, rows, "nothing archived, trashed or reported")
        XCTAssertEqual(c.searchFocusRequests, searches)
        XCTAssertNil(c.composeIntent, "nothing replied to")
    }

    // MARK: Review Focus 5: the Mac preset and a modal never consume

    func testMacPresetPassesEveryKeyThrough() async throws {
        let c = try await coordinator()
        let (window, _) = try hostedList(c)
        await c.select(c.list.rows[0].id)
        c.keyboardPreset = .mac
        let router = MailboxKeyRouter(coordinator: c, window: window)
        let event = key("e", in: window)
        XCTAssertTrue(router.handle(event) === event)
        await settle(router, c)
        XCTAssertEqual(c.list.rows.count, 4)
    }

    func testSwitchingThePresetTakesEffectAtOnce() async throws {
        let c = try await coordinator()
        let (window, _) = try hostedList(c)
        await c.select(c.list.rows[0].id)
        let router = MailboxKeyRouter(coordinator: c, window: window)
        c.keyboardPreset = .mac
        XCTAssertNotNil(router.handle(key("e", in: window)))
        c.keyboardPreset = .gmail
        XCTAssertNil(router.handle(key("e", in: window)), "the same router, the next key, no relaunch")
        await settle(router, c)
        XCTAssertEqual(c.list.rows.count, 3)
    }

    func testAModalOwnsTheKeyboard() async throws {
        let c = try await coordinator()
        let (window, _) = try hostedList(c)
        await c.select(c.list.rows[0].id)
        c.viewDidPresentModal()
        let router = MailboxKeyRouter(coordinator: c, window: window)
        let event = key("e", in: window)
        XCTAssertTrue(router.handle(event) === event)
        c.viewDidDismissModal()
    }

    func testAnotherWindowsKeysAreNotOurs() async throws {
        let c = try await coordinator()
        let (window, _) = try hostedList(c)
        await c.select(c.list.rows[0].id)
        let other = NSWindow(contentRect: .init(x: 0, y: 0, width: 10, height: 10), styleMask: [.titled],
                             backing: .buffered, defer: false)
        let router = MailboxKeyRouter(coordinator: c, window: window)
        let event = key("e", in: other)
        XCTAssertTrue(router.handle(event) === event)
    }

    // MARK: The router acts

    func testEArchivesFromTheListAndOpensTheNextRow() async throws {
        let c = try await coordinator()
        let (window, _) = try hostedList(c)
        let first = c.list.rows[0].id, second = c.list.rows[1].id
        await c.select(first)
        let router = MailboxKeyRouter(coordinator: c, window: window)
        XCTAssertNil(router.handle(key("e", in: window)), "consumed")
        await settle(router, c)
        XCTAssertFalse(c.list.rows.map(\.id).contains(first))
        XCTAssertEqual(c.selectedTarget, second)
    }

    // MARK: Review Focus 2: a held destructive key acts once

    func testARepeatedArchiveKeyActsOnce() async throws {
        let c = try await coordinator()
        let (window, _) = try hostedList(c)
        await c.select(c.list.rows[0].id)
        let router = MailboxKeyRouter(coordinator: c, window: window)
        _ = router.handle(key("e", in: window))
        for _ in 0..<5 {
            XCTAssertNil(router.handle(key("e", repeat: true, in: window)),
                         "a held `e` still has a shortcut: its repeats must not reach type-select")
        }
        await settle(router, c)
        XCTAssertEqual(c.list.rows.count, 3, "one archive, not six")
    }

    // MARK: Review Focus 3: an unavailable bound key is swallowed, not type-selected

    func testAnUnavailableBoundKeyIsSwallowed() async throws {
        let c = try await coordinator("SENT")
        let (window, table) = try hostedList(c)
        let first = c.list.rows[0].id
        await c.select(first)
        let router = MailboxKeyRouter(coordinator: c, window: window)
        XCTAssertNil(router.handle(key("e", in: window)), "archive does not apply in Sent, but `e` is bound")
        await settle(router, c)
        XCTAssertEqual(c.selectedTarget, first, "the selection did not jump to a sender starting with E")
        XCTAssertEqual(table.selectedRow, 0)
        let unbound = key("w", in: window)
        XCTAssertTrue(router.handle(unbound) === unbound, "an UNBOUND key still passes through")
    }

    /// A Gmail key we do not implement (`x`, `m`, ⇧R...) is swallowed: passed on, type-select would jump
    /// to a sender starting with that letter and open it (final review, finding 2).
    func testAReservedKeyIsSwallowedAndMovesNothing() async throws {
        let c = try await coordinator()
        let (window, table) = try hostedList(c)
        let first = c.list.rows[0].id
        await c.select(first)
        await settle(nil, c)
        let router = MailboxKeyRouter(coordinator: c, window: window)
        for (ch, mods) in [("x", []), ("m", []), ("R", .shift), ("*", .shift), ("]", [])]
            as [(String, NSEvent.ModifierFlags)] {
            XCTAssertNil(router.handle(key(ch, mods, in: window)), "'\(ch)' reached type-select")
        }
        await settle(router, c)
        XCTAssertEqual(c.selectedTarget, first, "the selection did not move")
        XCTAssertEqual(table.selectedRow, 0)
        XCTAssertEqual(c.list.rows.count, 4, "a reserved key does nothing else")
        XCTAssertNil(c.composeIntent)
        let unbound = key("w", in: window)
        XCTAssertTrue(router.handle(unbound) === unbound, "an unbound, non-reserved key still passes through")
    }

    func testJAndKMoveThroughTheList() async throws {
        let c = try await coordinator()
        let (window, _) = try hostedList(c)
        let ids = c.list.rows.map(\.id)
        await c.select(ids[0])
        await settle(nil, c)
        let router = MailboxKeyRouter(coordinator: c, window: window)
        XCTAssertNil(router.handle(key("j", in: window)))
        await settle(router, c)
        XCTAssertEqual(c.selectedTarget, ids[1])
        XCTAssertNil(router.handle(key("k", in: window)))
        await settle(router, c)
        XCTAssertEqual(c.selectedTarget, ids[0])
    }

    /// `j` typed in the email drives the list's table, remembered from when the list last had the
    /// keyboard, so it moves, scrolls and pages exactly as the list's own Down arrow does.
    func testJFromTheEmailViewDrivesTheRememberedTable() async throws {
        let c = try await coordinator()
        let list = NSHostingView(rootView: ListProbe(coordinator: c))
        list.frame = NSRect(x: 0, y: 0, width: 420, height: 400)
        let web = PaneScrollingWebView(frame: NSRect(x: 420, y: 0, width: 300, height: 400),
                                       configuration: WKWebViewConfiguration())
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 720, height: 400))
        container.addSubview(list)
        container.addSubview(web)
        let window = NSWindow(contentRect: container.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = container
        list.layoutSubtreeIfNeeded()
        let table = try XCTUnwrap(Self.firstTable(in: list))
        let ids = c.list.rows.map(\.id)
        await c.select(ids[0])
        await settle(nil, c)
        let router = MailboxKeyRouter(coordinator: c, window: window)

        window.makeFirstResponder(table)
        c.keyboardPane = .list
        let unbound = key("w", in: window)
        XCTAssertTrue(router.handle(unbound) === unbound, "the router remembers the table on any key")

        XCTAssertTrue(window.makeFirstResponder(web))
        XCTAssertNil(router.handle(key("j", in: window)))
        // Synchronous: the table's own arrow handling moved it before `handle` returned. The coordinator
        // fallback (`selectAdjacent`) is an async Task and could not have, so this pins the table path.
        XCTAssertEqual(table.selectedRow, 1, "j went through the remembered table, not the fallback")
        await settle(router, c)
        XCTAssertEqual(c.selectedTarget, ids[1], "j in the email moved the list's selection down one")
    }

    func testREpliesFromTheEmailView() async throws {
        let c = try await coordinator()
        await c.select(c.list.rows[0].id)
        let web = PaneScrollingWebView(frame: NSRect(x: 0, y: 0, width: 300, height: 200),
                                       configuration: WKWebViewConfiguration())
        let window = NSWindow(contentRect: web.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = web
        window.makeFirstResponder(web)
        c.keyboardPane = .list
        let router = MailboxKeyRouter(coordinator: c, window: window)
        XCTAssertNil(router.handle(key("r", in: window)))
        await settle(router, c)
        guard case .reply = c.composeIntent else { return XCTFail("expected a reply, got \(String(describing: c.composeIntent))") }
    }

    func testZUndoesThroughTheResponderChain() async throws {
        let c = try await coordinator()
        let (window, _) = try hostedList(c)
        let router = MailboxKeyRouter(coordinator: c, window: window)
        var undid = 0
        router.undo = { undid += 1 }
        XCTAssertNil(router.handle(key("z", in: window)))
        XCTAssertEqual(undid, 1)
    }

    // MARK: Helpers

    private static func firstTable(in view: NSView) -> NSTableView? {
        if let t = view as? NSTableView { return t }
        for sub in view.subviews { if let t = firstTable(in: sub) { return t } }
        return nil
    }

    private struct ListProbe: View {
        let coordinator: MailboxCoordinator
        @FocusState private var pane: MailboxPane?
        var body: some View {
            MailListView(coordinator: coordinator, focusedPane: $pane)
                .environment(\.palette, .light)
                .frame(width: 420, height: 400)
        }
    }
}
