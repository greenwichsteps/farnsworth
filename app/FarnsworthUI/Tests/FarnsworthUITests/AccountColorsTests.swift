import XCTest
import SwiftUI
import AppKit
@testable import FarnsworthUI
import MailStore

/// Per-account colors (GRE-208): none until the person picks one in Settings > Accounts (another Mac mail app's
/// way), kept across launches, and drawn as a lettered badge at the end of a list row's first line
/// only for an account with a color, and only while the list shows more than one account.
@MainActor
final class AccountColorsTests: XCTestCase {
    private func accounts(_ n: Int) -> [Account] {
        (0..<n).map { Account(id: "acct-\($0)", email: "a\($0)@x.com", sortIndex: $0) }
    }

    // MARK: no color until one is picked (another Mac mail app's way, founder 2026-11-26)

    /// No defaults: an account has no color, and so no badge, until the person picks one.
    func testNoAccountHasAColorUntilOneIsPicked() {
        let colors = AccountColors(defaults: .transient())
        colors.update(accounts: accounts(3))
        XCTAssertEqual(colors.colors, [:])
        XCTAssertEqual(colors.badges, [:])
    }

    /// Two accounts, so a write that lands on the wrong account (or on every account) is seen.
    func testPickingAColorPersistsAndOnlyAffectsThatAccount() {
        let storage = AccountColorDefaults.transient()
        let colors = AccountColors(defaults: storage)
        colors.update(accounts: accounts(2))
        colors.set(.teal, for: "acct-1")

        XCTAssertEqual(colors.colors, ["acct-1": .teal])
        let relaunched = AccountColors(defaults: storage)
        relaunched.update(accounts: accounts(2))
        XCTAssertEqual(relaunched.colors, ["acct-1": .teal])
        XCTAssertNil(relaunched.colors["acct-0"])
    }

    /// None in the picker takes the color, and the badge, away again, and that is kept too.
    func testChoosingNoneClearsTheColorAndTheBadge() {
        let storage = AccountColorDefaults.transient()
        let colors = AccountColors(defaults: storage)
        colors.update(accounts: accounts(2))
        colors.set(.teal, for: "acct-0")
        colors.set(.green, for: "acct-1")
        XCTAssertNotNil(colors.badges["acct-0"])

        colors.set(nil, for: "acct-0")

        XCTAssertNil(colors.colors["acct-0"])
        XCTAssertNil(colors.badges["acct-0"])
        XCTAssertEqual(colors.colors["acct-1"], .green, "the other account keeps its color")
        let relaunched = AccountColors(defaults: storage)
        relaunched.update(accounts: accounts(2))
        XCTAssertEqual(relaunched.colors, ["acct-1": .green])
    }

    /// The person may give two accounts the same color.
    func testAChosenDuplicateIsKept() {
        let colors = AccountColors(defaults: .transient())
        colors.update(accounts: accounts(2))
        colors.set(.pink, for: "acct-0")
        colors.set(.pink, for: "acct-1")
        colors.update(accounts: accounts(2))
        XCTAssertEqual(colors.colors, ["acct-0": .pink, "acct-1": .pink])
    }

    func testAnUnknownStoredValueReadsAsNoColor() {
        let storage = AccountColorDefaults.transient()
        storage.write("acct-0", "chartreuse")
        let colors = AccountColors(defaults: storage)
        colors.update(accounts: accounts(1))
        XCTAssertNil(colors.colors["acct-0"])
    }

    // MARK: palette

    /// Every color, in both themes, clears the 3:1 non-text floor on every ground it is drawn on (the
    /// list and the sidebar), so a bar or dot is never invisible.
    func testEveryColorIsVisibleOnBothGroundsInBothThemes() {
        for color in AccountColor.allCases {
            for dark in [false, true] {
                for ground in [LabelColor.listGround(dark: dark), LabelColor.sidebarGround(dark: dark)] {
                    let ratio = LabelColor.contrast(color.value(dark: dark), ground)
                    XCTAssertGreaterThanOrEqual(ratio, LabelColor.minimumRatio,
                                                "\(color) dark=\(dark) is \(ratio):1")
                }
            }
        }
    }

    func testTitlesAreAmericanAndNamed() {
        XCTAssertEqual(AccountColor.graphite.title, "Graphite")
        XCTAssertEqual(Set(AccountColor.allCases.map(\.title)).count, AccountColor.allCases.count)
    }

    // MARK: the row badge's letter

    func testTheNicknameWinsTheLetter() {
        XCTAssertEqual(AccountBadge.letter(nickname: "work", address: "lee@greystoneco.example"), "W")
        XCTAssertEqual(AccountBadge.letter(nickname: "  personal ", address: "pat_quinn@gmail.com"), "P")
    }

    func testWithNoNicknameTheDomainGivesTheLetter() {
        XCTAssertEqual(AccountBadge.letter(nickname: nil, address: "pat_quinn@gmail.com"), "G")
        XCTAssertEqual(AccountBadge.letter(nickname: nil, address: "lee@greystoneco.example"), "G")
        XCTAssertEqual(AccountBadge.letter(nickname: nil, address: "lee@riverlight.example"), "R")
        XCTAssertEqual(AccountBadge.letter(nickname: "", address: "lee@riverlight.example"), "R", "blank is no nickname")
        XCTAssertEqual(AccountBadge.letter(nickname: "   ", address: "lee@riverlight.example"), "R")
    }

    func testAnAddressWithNoDomainFallsBackToItsFirstLetter() {
        XCTAssertEqual(AccountBadge.letter(nickname: nil, address: "primary"), "P")
        XCTAssertEqual(AccountBadge.letter(nickname: nil, address: "odd@"), "O")
        XCTAssertEqual(AccountBadge.letter(nickname: nil, address: ""), "?")
    }

    /// The badge is precomputed per account, from its nickname or address, and follows a color change.
    func testBadgesArePrecomputedPerAccount() {
        let colors = AccountColors(defaults: .transient())
        colors.update(accounts: [Account(id: "x", email: "lee@greystoneco.example", sortIndex: 0),
                                 Account(id: "y", email: "lee@riverlight.example", sortIndex: 1, nickname: "Work")])
        colors.set(.blue, for: "x")
        colors.set(.orange, for: "y")
        XCTAssertEqual(colors.badges["x"], AccountBadge(color: .blue, letter: "G"))
        XCTAssertEqual(colors.badges["y"], AccountBadge(color: .orange, letter: "W"))
        colors.set(.teal, for: "y")
        XCTAssertEqual(colors.badges["y"], AccountBadge(color: .teal, letter: "W"))
        XCTAssertEqual(colors.badges["x"]?.color, .blue)
    }

    /// The badge's white letter on its fill, in both themes and on a selected row (the fill keeps its
    /// color there): the contrast that decides whether the letter can be read.
    func testTheBadgeLetterIsLegibleOnEveryFill() {
        let white = DSColor(r: 1, g: 1, b: 1, a: 1)
        for color in AccountColor.allCases {
            let ratio = LabelColor.contrast(white, color.badgeFill)
            XCTAssertGreaterThanOrEqual(ratio, AccountColor.badgeTextRatio, "\(color) is \(ratio):1")
        }
    }

    /// The fill reads as a shape on both list grounds.
    func testTheBadgeIsVisibleOnBothListGrounds() {
        for color in AccountColor.allCases {
            for dark in [false, true] {
                let ratio = LabelColor.contrast(color.badgeFill, LabelColor.listGround(dark: dark))
                XCTAssertGreaterThanOrEqual(ratio, LabelColor.minimumRatio, "\(color) dark=\(dark) is \(ratio):1")
            }
        }
    }

    // MARK: the menu dot

    /// The menu item's image is the account's color in the menu's own appearance, and not a template
    /// (a template would be drawn in the menu's text color and lose the hue).
    func testTheMenuDotIsTheColorInEachAppearance() throws {
        let image = AccountColorDot.image(.orange)
        XCTAssertFalse(image.isTemplate)
        for (dark, name) in [(false, NSAppearance.Name.aqua), (true, .darkAqua)] {
            let rep = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 16, pixelsHigh: 16,
                                                     bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                                     isPlanar: false, colorSpaceName: .deviceRGB,
                                                     bytesPerRow: 0, bitsPerPixel: 0))
            let ctx = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: rep))
            NSAppearance(named: name)!.performAsCurrentDrawingAppearance {
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = ctx
                image.draw(in: NSRect(x: 0, y: 0, width: 16, height: 16))
                NSGraphicsContext.restoreGraphicsState()
            }
            let center = try XCTUnwrap(rep.colorAt(x: 8, y: 8)?.usingColorSpace(.sRGB))
            let want = AccountColor.orange.value(dark: dark)
            XCTAssertEqual(Double(center.greenComponent), want.g, accuracy: 0.08, "dark=\(dark)")
            XCTAssertEqual(Double(center.blueComponent), want.b, accuracy: 0.08, "dark=\(dark)")
        }
    }

    // MARK: the row badge

    private let a = Account.migratedID
    private let b = "second"

    private func twoAccountStore() async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertAccount(Account(id: a, email: "a@x.com", sortIndex: 0, setupCompletedAt: .distantPast))
        try await s.upsertAccount(Account(id: b, email: "b@x.com", sortIndex: 1, setupCompletedAt: .distantPast))
        for account in [a, b] {
            try await s.upsertLabels(["INBOX", "UNREAD"].map { Label(id: $0, name: $0, type: "system", accountId: account) })
        }
        for (i, (id, account)) in [("a-1", a), ("b-1", b), ("a-2", a), ("b-2", b)].enumerated() {
            try await s.upsertThreads([Thread(id: "t-\(id)", accountId: account)])
            try await s.upsertMessages([Message(id: id, threadId: "t-\(id)", sender: "Ada Lovelace <ada@x.com>",
                                                subject: "Subject \(id)", snippet: "A snippet for \(id)",
                                                internalDate: Date(timeIntervalSince1970: 500 + Double(i)),
                                                accountId: account)])
            try await s.upsertMessageLabels([MessageLabel(messageId: id, labelId: "INBOX", accountId: account)])
        }
        return s
    }

    private func coordinator(_ store: MailStore, colors: AccountColors) async -> MailboxCoordinator {
        let c = MailboxCoordinator(store: store, scopeDefaults: .transient(), notificationDefaults: .transient(),
                                   focusPauseDefaults: .transient(), focusAccountDirectory: .transient(),
                                   accountColors: colors)
        await c.start()
        return c
    }

    /// The coordinator hands out no colors of its own.
    /// GRE-742: macOS 27 hides a menu item's image unless the item asks for `.labelStyle(.titleAndIcon)`
    /// (the same rule GRE-471 met in the Go menu), so the dot vanished from the account picker and the
    /// From menu. Every menu draws the dot through `AccountMenuLabel`, which asks for it; a menu cannot be
    /// rendered headlessly, so this reads the source, and the live capture is the proof it draws.
    func testEveryMenuDrawsTheDotThroughTheLabelThatAsksForIcons() throws {
        let sources = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources")
        let files = FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil)!
            .compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" }
        var callers: [String] = []
        var labelUsers: [String] = []
        for file in files {
            let text = try String(contentsOf: file, encoding: .utf8)
            if text.contains("AccountColorDot.image(") { callers.append(file.lastPathComponent) }
            if text.contains("AccountMenuLabel(") { labelUsers.append(file.lastPathComponent) }
        }
        XCTAssertEqual(callers, ["AccountColor.swift"], "the dot is drawn only inside AccountMenuLabel")
        XCTAssertEqual(Set(labelUsers), ["SidebarView.swift", "ComposeWindow.swift"], "both menus use it")
        let own = try String(contentsOf: sources.appendingPathComponent("FarnsworthUI/AccountColor.swift"), encoding: .utf8)
        let body = own.components(separatedBy: "struct AccountMenuLabel").last ?? ""
        XCTAssertTrue(body.contains(".labelStyle(.titleAndIcon)"), "macOS 27 hides menu images without it")
    }

    func testTheCoordinatorAssignsNoColors() async throws {
        let colors = AccountColors(defaults: .transient())
        let c = await coordinator(try await twoAccountStore(), colors: colors)
        XCTAssertEqual(c.knownAccounts.count, 2)
        XCTAssertEqual(colors.colors, [:])
        XCTAssertNil(c.rowAccountBadge(for: a))
        XCTAssertNil(c.rowAccountBadge(for: b))
    }

    /// Only the account with a color shows a badge, and only with more than one account in scope.
    func testTheBadgeShowsOnlyForAColoredAccountWithMoreThanOneInScope() async throws {
        let colors = AccountColors(defaults: .transient())
        let c = await coordinator(try await twoAccountStore(), colors: colors)
        colors.set(.green, for: b)
        XCTAssertEqual(c.scopedAccounts, [a, b])
        XCTAssertNil(c.rowAccountBadge(for: a), "no color picked: no badge")
        XCTAssertEqual(c.rowAccountBadge(for: b), colors.badges[b])
        XCTAssertNotNil(c.rowAccountBadge(for: b))

        await c.setScope(.account(b))
        XCTAssertEqual(c.scopedAccounts, [b])
        XCTAssertNil(c.rowAccountBadge(for: b), "one account in scope: no badge")

        await c.setScope(.all)
        XCTAssertNotNil(c.rowAccountBadge(for: b))
    }

    func testOneAccountNeverShowsABadge() async throws {
        let s = try MailStore()
        try await s.upsertAccount(Account(id: a, email: "a@x.com", sortIndex: 0, setupCompletedAt: .distantPast))
        let colors = AccountColors(defaults: .transient())
        let c = await coordinator(s, colors: colors)
        colors.set(.purple, for: a)
        XCTAssertEqual(c.scope, .all)
        XCTAssertNil(c.rowAccountBadge(for: a))
    }

    /// A change made in Settings reaches the rows without a reload: both read the one owner.
    func testAChangeReachesTheRowsAtOnce() async throws {
        let colors = AccountColors(defaults: .transient())
        let c = await coordinator(try await twoAccountStore(), colors: colors)
        colors.set(.orange, for: b)
        XCTAssertEqual(c.rowAccountBadge(for: b)?.color, .orange)
        colors.set(nil, for: b)
        XCTAssertNil(c.rowAccountBadge(for: b))
    }

    // MARK: renders

    private func render<V: View>(_ view: V, size: CGSize, dark: Bool) throws -> NSBitmapImageRep {
        let host = NSHostingView(rootView: view.environment(\.palette, dark ? .dark : .light))
        host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        host.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = host.appearance
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.3))
        host.layoutSubtreeIfNeeded()
        let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        window.close()
        return rep
    }

    private func save(_ rep: NSBitmapImageRep, _ name: String) throws {
        guard let dir = ProcessInfo.processInfo.environment["FW_RENDER_DIR"] else { return }
        try XCTUnwrap(rep.representation(using: .png, properties: [:]))
            .write(to: URL(fileURLWithPath: dir).appendingPathComponent("colors-\(name).png"))
    }

    /// The palette colors found in a vertical strip of the image, `from` to `to` points across: each
    /// saturated pixel is matched to the nearest badge fill. Nearest rather than exact because the
    /// bitmap comes back through the display's color profile, which shifts every channel a little.
    private func paletteColors(in rep: NSBitmapImageRep, from: Double, to: Double) -> Set<AccountColor> {
        let scale = Double(rep.pixelsWide) / rep.size.width
        var found: Set<AccountColor> = []
        for x in Int(from * scale)..<Int(to * scale) {
            for y in stride(from: 0, to: rep.pixelsHigh, by: 2) {
                guard let p = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                let (r, g, b) = (Double(p.redComponent), Double(p.greenComponent), Double(p.blueComponent))
                guard max(r, g, b) - min(r, g, b) > 0.25 else { continue }   // greys, grounds, white letters
                let nearest = AccountColor.allCases.min { lhs, rhs in
                    func d(_ c: AccountColor) -> Double {
                        let v = c.badgeFill
                        return pow(v.r - r, 2) + pow(v.g - g, 2) + pow(v.b - b, 2)
                    }
                    return d(lhs) < d(rhs)
                }
                if let nearest { found.insert(nearest) }
            }
        }
        return found
    }

    /// All Accounts with two accounts: each row's badge is its account's color, at the row's trailing
    /// end, and nothing at the leading edge (the bar is gone). One account in scope: no badge.
    /// A third pass selects a row, for a picture of the badge on the selection.
    func testRenderTheListWithTwoAccounts() async throws {
        let width = 420.0
        for dark in [false, true] {
            let colors = AccountColors(defaults: .transient())
            let c = await coordinator(try await twoAccountStore(), colors: colors)
            await c.select(item: .systemLabel(id: "INBOX", name: "Inbox"))
            XCTAssertEqual(c.list.rows.count, 4)
            let view = RowsPreview(coordinator: c).frame(width: width)
            let size = CGSize(width: width, height: 300)
            let uncolored = try render(view, size: size, dark: dark)
            try save(uncolored, "list-no-colors-\(dark ? "dark" : "light")")
            XCTAssertEqual(paletteColors(in: uncolored, from: width - 48, to: width), [],
                           "no color picked: no badge, dark=\(dark)")

            colors.set(.orange, for: b)
            let rep = try render(view, size: size, dark: dark)
            try save(rep, "list-all-accounts-\(dark ? "dark" : "light")")
            // Contains, not equals: anti-aliased edges blend with the ground and land nearest others.
            let trailing = paletteColors(in: rep, from: width - 48, to: width)
            XCTAssertTrue(trailing.contains(.orange), "b's badge, dark=\(dark)")
            XCTAssertEqual(paletteColors(in: rep, from: 0, to: 16), [], "no leading bar, dark=\(dark)")

            c.selectFromList([c.list.rows[1].id])
            let selected = try render(view, size: size, dark: dark)
            try save(selected, "list-selected-\(dark ? "dark" : "light")")

            await c.setScope(.account(b))
            let single = try render(view, size: size, dark: dark)
            try save(single, "list-one-account-\(dark ? "dark" : "light")")
            XCTAssertEqual(paletteColors(in: single, from: width - 48, to: width), [],
                           "no badge with one account, dark=\(dark)")
        }
    }

    /// The Accounts pane's picker: every swatch drawn, the chosen one ringed.
    func testRenderTheAccountsPanePicker() throws {
        for dark in [false, true] {
            let view = AccountColorPicker(selection: nil, onPick: { _ in })
                .padding(12)
                .frame(width: 320, height: 60)
                .background(dark ? Color(white: 0.16) : Color.white)
            let rep = try render(view, size: CGSize(width: 320, height: 60), dark: dark)
            try save(rep, "picker-\(dark ? "dark" : "light")")
        }
    }

    /// The pane's form with the Color row in it, as Settings draws it.
    func testRenderTheAccountColorRowInAForm() throws {
        for dark in [false, true] {
            let view = Form {
                TextField("Description", text: .constant("lee@greystoneco.example"))
                AccountColorRow(accountID: "a", colors: {
                    let c = AccountColors(defaults: .transient())
                    c.update(accounts: [Account(id: "a", sortIndex: 0)])
                    c.set(.teal, for: "a")
                    return c
                }())
            }
            .formStyle(.grouped)
            .frame(width: 460, height: 150)
            let rep = try render(view, size: CGSize(width: 460, height: 150), dark: dark)
            try save(rep, "accounts-pane-\(dark ? "dark" : "light")")
        }
    }
}

/// Just the list's rows, as `MailListView` lays them out, without the split view around them.
private struct RowsPreview: View {
    let coordinator: MailboxCoordinator
    var body: some View {
        List(coordinator.list.rows) { row in
            MailRowView(row: row, coordinator: coordinator)
                // The selection as `MailListView` draws it, so the selected picture is the real one.
                .listRowBackground(coordinator.selectedTargets.contains(row.id)
                    ? RoundedRectangle(cornerRadius: MailboxColumns.selectionCornerRadius, style: .continuous)
                        .fill(Color(nsColor: .selectedContentBackgroundColor))
                        .padding(.horizontal, MailboxColumns.selectionInset)
                    : nil)
        }
        .environment(\.appearsActive, true)
    }
}
