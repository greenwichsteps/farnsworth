import XCTest
import SwiftUI
import AppKit
import MailStore
@testable import FarnsworthUI

/// A row must stay inside its column at the narrowest width that column can reach.
///
/// This exists because the app has already shipped the opposite once: GRE-483 put a bare `.fixedSize()`
/// on the sender token, which refuses to compress HORIZONTALLY, so at narrow pane widths the header
/// demanded its ideal width and the reading pane's layout blew out past its column. Nothing in the
/// suite could see it; the founder found it in a screenshot.
///
/// Both rows now carry a deliberate `.fixedSize(horizontal: true, vertical: false)` on the date, which
/// is the same hazard pointed at a different view (GRE-450), so the hazard is worth a test rather than
/// a comment. The check renders the real view into a frame of the column's minimum width, inside a
/// much wider transparent host that does NOT clip, and then looks for ink to the right of the frame.
/// A view that overflows draws there; a view that truncates does not.
@MainActor
final class RowOverflowTests: XCTestCase {
    /// How far past the frame to look. Generous, because an overflowing row overflows by a lot.
    private static let slack: CGFloat = 300

    private func inkBeyond<V: View>(_ content: V, width: CGFloat) throws -> Int {
        let framed = HStack(spacing: 0) {
            content.frame(width: width, alignment: .leading)
            Spacer(minLength: 0)
        }
        .frame(width: width + Self.slack, alignment: .leading)

        let host = NSHostingView(rootView: framed)
        host.frame = NSRect(x: 0, y: 0, width: width + Self.slack,
                            height: max(host.fittingSize.height, 1))
        host.layoutSubtreeIfNeeded()
        let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)

        // 2pt of grace for antialiasing on the boundary itself.
        let from = Int((width + 2) * CGFloat(rep.pixelsWide) / host.bounds.width)
        var ink = 0
        for y in 0 ..< rep.pixelsHigh {
            for x in from ..< rep.pixelsWide where (rep.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.02 {
                ink += 1
            }
        }
        return ink
    }

    /// GRE-383: the service rows at onboarding width, in both appearances, with the longest note the
    /// view can show.
    func testServiceChoicesFitAtOnboardingWidth() async throws {
        let mac = MacContactsSetting(access: DeniedAccess(), defaults: UserDefaults(suiteName: "svc-\(UUID())")!)
        await mac.setOn(true)
        XCTAssertNotNil(mac.note, "the fixture must draw the note")
        for (name, palette) in [("light", Palette.light), ("dark", Palette.dark)] {
            let view = ServiceChoicesView(services: .constant([.contacts]), mac: mac,
                                          notes: [.calendar: "Google did not grant access."])
                .environment(\.palette, palette)
            XCTAssertEqual(try inkBeyond(view, width: 360), 0, "\(name): drew outside 360pt")
            if let out = ProcessInfo.processInfo.environment["FW_RENDER_DIR"] {
                let host = NSHostingView(rootView: view.frame(width: 360).padding())
                host.frame = NSRect(x: 0, y: 0, width: 392, height: max(host.fittingSize.height, 1))
                host.layoutSubtreeIfNeeded()
                if let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
                    host.cacheDisplay(in: host.bounds, to: rep)
                    try rep.representation(using: .png, properties: [:])?
                        .write(to: URL(fileURLWithPath: out).appendingPathComponent("service-choices-\(name).png"))
                }
            }
        }
    }

    /// GRE-577: a blocked sender's row in Settings > Filters, with an address far longer than the row,
    /// truncates in the middle rather than pushing Unblock out, light and dark.
    func testBlockedSenderRowFitsANarrowPane() throws {
        let model = FilterSettingsModel(store: try MailStore(), accountId: "a")
        let spec = BlockFilter.spec(blocking: "a-very-long-newsletter-sender-name.with.dots+tracking@mail.marketing.example.co.uk",
                                    accountId: "a")
        for scheme in [ColorScheme.light, .dark] {
            let view = BlockedSenderRow(spec: spec, model: model).environment(\.colorScheme, scheme)
            XCTAssertGreaterThan(try totalInk(view, width: 260), 0, "\(scheme): the row drew nothing")
            XCTAssertEqual(try inkBeyond(view, width: 260), 0, "\(scheme): drew outside 260pt")
        }
    }

    private struct DeniedAccess: MacContactsAccess {
        func status() -> MacContactsStatus { .denied }
        func request() async -> Bool { false }
    }

    /// Total ink of `view` rendered at `width`.
    private func totalInk<V: View>(_ view: V, width: CGFloat) throws -> Int {
        let host = NSHostingView(rootView: view.frame(width: width, alignment: .leading))
        host.frame = NSRect(x: 0, y: 0, width: width, height: max(host.fittingSize.height, 1))
        host.layoutSubtreeIfNeeded()
        let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        var ink = 0
        for y in 0 ..< rep.pixelsHigh {
            for x in 0 ..< rep.pixelsWide where (rep.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.02 { ink += 1 }
        }
        return ink
    }

    /// The row titles are drawn in `palette.text`. Rendering again with that one colour transparent
    /// must change a lot of pixels: without a title foreground style the titles took the system colour and
    /// this difference collapsed (the "no overflow" check above passes on missing text). Counted as pixels
    /// that DIFFER, not as ink: the sign-in rows sit on an opaque panel (2026-11-09), so every pixel is ink.
    func testServiceChoiceTitlesAreDrawnInTheTextColour() throws {
        let mac = MacContactsSetting(access: DeniedAccess(), defaults: UserDefaults(suiteName: "svc-\(UUID())")!)
        func render(_ text: DSColor) throws -> NSBitmapImageRep {
            let l = Palette.light
            let p = Palette(bg: l.bg, surface: l.surface, surfaceRaised: l.surfaceRaised, text: text,
                            textMuted: l.textMuted, border: l.border, hover: l.hover, accent: l.accent,
                            accentPress: l.accentPress, accentTint: l.accentTint, onAccent: l.onAccent,
                            danger: l.danger, success: l.success, onSelection: l.onSelection, chrome: l.chrome)
            let host = NSHostingView(rootView: ServiceChoicesView(services: .constant([.contacts]), mac: mac)
                .environment(\.palette, p).frame(width: 360, alignment: .leading))
            host.frame = NSRect(x: 0, y: 0, width: 360, height: max(host.fittingSize.height, 1))
            host.layoutSubtreeIfNeeded()
            let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            return rep
        }
        let a = try render(Palette.light.text), b = try render(.rgba(0, 0, 0, 0))
        XCTAssertEqual(a.pixelsWide, b.pixelsWide); XCTAssertEqual(a.pixelsHigh, b.pixelsHigh)
        var changed = 0
        for y in 0 ..< min(a.pixelsHigh, b.pixelsHigh) {
            for x in 0 ..< min(a.pixelsWide, b.pixelsWide) {
                guard let p = a.colorAt(x: x, y: y), let q = b.colorAt(x: x, y: y) else { continue }
                if abs(p.brightnessComponent - q.brightnessComponent) + abs(p.alphaComponent - q.alphaComponent) > 0.1 { changed += 1 }
            }
        }
        XCTAssertGreaterThan(changed, 800, "titles changed \(changed) px")
    }

    func testAMessageListRowStaysInsideTheNarrowestListColumn() throws {
        let row = MailRow(id: .thread("t1"), threadID: "t1",
                          participants: [Person(name: "Morgan Okonkwo", address: "morgan@example.com"),
                                         Person(name: "Lee Wang", address: "lee@greystoneco.example"),
                                         Person(name: "Riley Fernsby", address: "riley@example.com")],
                          draftCount: 2,
                          subject: "A subject long enough to need truncating in any column",
                          snippet: "And a snippet that is longer still, so nothing here can fit",
                          date: "May 2, 2026",   // wide on purpose: it is the fixed part of the line
                          isUnread: true, isStarred: true, isInInbox: true,
                          chips: [RowChip(name: "Mercury", isSystem: false)], messageCount: 12)
        let view = MailRowView(row: row, coordinator: MailboxCoordinator(store: try MailStore(),
                                                                         flush: NoFlush()))
            .environment(\.palette, Palette.light)
            .environment(\.selfAddress, "lee@greystoneco.example")
        XCTAssertEqual(try inkBeyond(view, width: MailboxColumns.listMin), 0,
                       "the row drew outside a \(MailboxColumns.listMin)pt list column")
    }

    /// Fix round 2026-12-20: a send that waits for the user's OK, with the longest text it carries,
    /// in the narrowest list column; and its draft-gone form.
    func testANeedsYourOKRowStaysInsideTheNarrowestList() throws {
        let entry = OutboxUIEntry(id: "1", to: "someone.with.a.long.address@greystoneco.example",
                                  subject: "A subject long enough to need truncating in any column",
                                  status: "queued", error: nil, needsYourOK: true)
        for gone in [false, true] {
            let view = NeedsYourOKRowView(entry: entry, draftGone: gone, openDraft: {}, discard: {})
                .environment(\.palette, Palette.light)
            XCTAssertEqual(try inkBeyond(view, width: MailboxColumns.listMin), 0,
                           "gone=\(gone): the row drew outside a \(MailboxColumns.listMin)pt list column")
            try appearanceRender(view, width: MailboxColumns.listMin, height: 140, dark: false,
                                 png: "outbox-needs-ok-\(gone ? "gone" : "open")")
        }
    }

    func testACodeRowStaysInsideTheNarrowestList() throws {
        let row = MailRow(id: .thread("t1"), threadID: "t1",
                          participants: [Person(name: "A Sender With A Rather Long Display Name", address: "no-reply@example.com")],
                          subject: "G-482913 is your verification code",
                          snippet: "Use it within 15 minutes", date: "May 2, 2026",
                          isUnread: true, isStarred: true, isInInbox: true, chips: [], messageCount: 1,
                          loginCode: "G-482913", loginCodeExpires: Date(timeIntervalSince1970: 1_800_000_900))
        let view = MailRowView(row: row, coordinator: MailboxCoordinator(store: try MailStore(),
                                                                         flush: NoFlush()))
            .environment(\.palette, Palette.light)
            .environment(\.selfAddress, "lee@greystoneco.example")
        XCTAssertEqual(try inkBeyond(view, width: MailboxColumns.listMin), 0,
                       "a code row drew outside a \(MailboxColumns.listMin)pt list column")
    }

    /// The sender's name is deliberately longer than a 320pt pane can hold. With an ordinary name the
    /// test was VACUOUS: nothing had to truncate, so pinning the sender's width changed nothing and the
    /// mutation survived. Verified by mutation in both directions.
    func testACollapsedMessageRowStaysInsideTheNarrowestReadingPane() throws {
        let m = ReadingMessage(id: "m1", accountId: Account.migratedID,
                               sender: "Morgan Okonkwo-Fernsby of the Long Name",
                               senderAddress: "morgan@example.com",
                               senderAddressDisplay: "morgan@example.com",
                               date: "May 2, 2026 at 1:23\u{202F}AM", dateCompact: "5/2/26",
                               snippet: "Here is the thing we talked about last week, at some length",
                               isUnread: true, isStarred: false, isSent: false, isDraft: false,
                               isInTrash: false, to: [], cc: [], bcc: [],
                               body: .plain(visible: "hi", quoted: nil), attachments: [],
                               isInSpam: false, hasRemoteImages: false, imagePolicy: .embeddedOnly)
        let view = CollapsedMessageRow(message: m, onOpen: {}, onToggleStar: {}, menu: .none)
            .environment(\.palette, Palette.light)
        XCTAssertEqual(try inkBeyond(view, width: MailboxColumns.detailMin), 0,
                       "the row drew outside a \(MailboxColumns.detailMin)pt reading pane")
    }

    /// The open message's header, which is the surface GRE-483 actually blew out. The sender token is a
    /// `Menu`, so this is also the one candidate in a `ViewThatFits` whose ideal width comes from a
    /// control rather than a `Text`.
    func testAnOpenMessageHeaderStaysInsideTheNarrowestReadingPane() throws {
        let m = ReadingMessage(id: "m1", accountId: Account.migratedID, sender: "Morgan Okonkwo",
                               senderAddress: "morgan@example.com",
                               senderAddressDisplay: "morgan@example.com",
                               date: "May 2, 2026 at 1:23\u{202F}AM", dateCompact: "5/2/26",
                               snippet: "x", isUnread: false, isStarred: false, isSent: false,
                               isDraft: false, isInTrash: false,
                               to: [Person(name: "Lee Wang", address: "lee@greystoneco.example")],
                               cc: [], bcc: [],
                               body: .plain(visible: "Hello there.", quoted: nil), attachments: [],
                               isInSpam: false, hasRemoteImages: false, imagePolicy: .embeddedOnly)
        let view = MessageView(message: m, store: try MailStore(), onCollapse: {}, onToggleStar: {}, menu: .none,
                               onLoadImages: {}, onAlwaysLoadImages: {}, onNotSpam: {},
                               onNewMessageTo: { _ in }, onSearchFor: { _ in },
                               onAttachmentAlert: { _ in })
            .environment(\.palette, Palette.light)
        XCTAssertEqual(try inkBeyond(view, width: MailboxColumns.detailMin), 0,
                       "the header drew outside a \(MailboxColumns.detailMin)pt reading pane")
    }

    /// The founder's narrow-pane case beside another Mac mail app (2026-12-05): sixteen recipients known only by
    /// address. They move under the buttons at full width; none of it may draw outside the pane.
    func testAManyRecipientHeaderStaysInsideTheNarrowestReadingPane() throws {
        let to = (1...16).map { Person(name: "recipient.number\($0)@gmail.com", address: "recipient.number\($0)@gmail.com") }
        let m = ReadingMessage(id: "m1", accountId: Account.migratedID, sender: "Dana Park",
                               senderAddress: "dana_park@gmail.com", senderAddressDisplay: "dana_park@gmail.com",
                               date: "Dec 5, 2026 at 11:16\u{202F}AM", dateCompact: "12/5/26",
                               snippet: "x", isUnread: false, isStarred: false, isSent: false,
                               isDraft: false, isInTrash: false, to: to, cc: [], bcc: [],
                               body: .plain(visible: "Hi all,", quoted: nil), attachments: [],
                               isInSpam: false, hasRemoteImages: false, imagePolicy: .embeddedOnly)
        let view = MessageView(message: m, store: try MailStore(), onCollapse: {}, onToggleStar: {}, menu: .none,
                               onLoadImages: {}, onAlwaysLoadImages: {}, onNotSpam: {},
                               onNewMessageTo: { _ in }, onSearchFor: { _ in },
                               onAttachmentAlert: { _ in })
            .environment(\.palette, Palette.light)
        XCTAssertEqual(try inkBeyond(view, width: MailboxColumns.detailMin), 0,
                       "a many-recipient header drew outside a \(MailboxColumns.detailMin)pt reading pane")
    }

    /// GRE-523: the spam bar and the remote-images bar together, which is how every Spam message with
    /// images opens, at the narrowest pane.
    func testAnOpenSpamMessagesBarsStayInsideTheNarrowestReadingPane() throws {
        let m = ReadingMessage(id: "m1", accountId: Account.migratedID, sender: "Linear Orbit, Inc.",
                               senderAddress: "invoice+statements@stripe.com",
                               senderAddressDisplay: "invoice+statements@stripe.com",
                               date: "Sep 25, 2026 at 11:53\u{202F}AM", dateCompact: "9/25/26",
                               snippet: "x", isUnread: false, isStarred: false, isSent: false,
                               isDraft: false, isInTrash: false, to: [], cc: [], bcc: [],
                               body: .plain(visible: "Your receipt.", quoted: nil), attachments: [],
                               isInSpam: true, hasRemoteImages: true, imagePolicy: .embeddedOnly)
        XCTAssertTrue(SpamBar.isShown(for: m) && RemoteImagesBar.isShown(for: m),
                      "the fixture must draw both bars, or this checks nothing")
        let view = MessageView(message: m, store: try MailStore(), onCollapse: {}, onToggleStar: {}, menu: .none,
                               onLoadImages: {}, onAlwaysLoadImages: {}, onNotSpam: {},
                               onNewMessageTo: { _ in }, onSearchFor: { _ in },
                               onAttachmentAlert: { _ in })
            .environment(\.palette, Palette.light)
        XCTAssertEqual(try inkBeyond(view, width: MailboxColumns.detailMin), 0,
                       "a spam message drew outside a \(MailboxColumns.detailMin)pt reading pane")
    }

    /// GRE-574: a newsletter's Unsubscribe bar at the narrowest pane, light and dark. The header and
    /// subject are long on purpose; the bar must wrap, not push the pane wider. The second check proves
    /// the bar drew at all, so the first cannot pass on a missing bar.
    func testAnOpenNewslettersUnsubscribeBarStaysInsideTheNarrowestReadingPane() throws {
        var m = ReadingMessage(id: "m1", accountId: Account.migratedID, sender: "The Very Long Weekly Newsletter Name",
                               senderAddress: "newsletter-noreply+weekly@marketing.list.example.com",
                               senderAddressDisplay: "newsletter-noreply+weekly@marketing.list.example.com",
                               date: "Nov 6, 2026 at 11:53\u{202F}PM", dateCompact: "11/6/26",
                               snippet: "x", isUnread: false, isStarred: false, isSent: false,
                               isDraft: false, isInTrash: false, to: [], cc: [], bcc: [],
                               body: .plain(visible: "This week.", quoted: nil), attachments: [],
                               isInSpam: false, hasRemoteImages: true, imagePolicy: .embeddedOnly)
        m.unsubscribe = UnsubscribeOffer.parse(listUnsubscribe: "<https://list.example/u>",
                                               post: "List-Unsubscribe=One-Click")
        XCTAssertTrue(UnsubscribeBar.isShown(for: m) && RemoteImagesBar.isShown(for: m),
                      "the fixture must draw both bars, or this checks nothing")
        var menu = MessageMenuActions.none
        menu.onUnsubscribe = {}
        func view(_ menu: MessageMenuActions, _ palette: Palette) throws -> some View {
            MessageView(message: m, store: try MailStore(), onCollapse: {}, onToggleStar: {}, menu: menu,
                        onLoadImages: {}, onAlwaysLoadImages: {}, onNotSpam: {},
                        onNewMessageTo: { _ in }, onSearchFor: { _ in },
                        onAttachmentAlert: { _ in })
                .environment(\.palette, palette)
        }
        for (name, palette) in [("light", Palette.light), ("dark", Palette.dark)] {
            XCTAssertEqual(try inkBeyond(view(menu, palette), width: MailboxColumns.detailMin), 0,
                           "\(name): a newsletter drew outside a \(MailboxColumns.detailMin)pt reading pane")
            let withBar = try totalInk(view(menu, palette), width: MailboxColumns.detailMin)
            let without = try totalInk(view(.none, palette), width: MailboxColumns.detailMin)
            XCTAssertGreaterThan(withBar - without, 500, "\(name): the bar drew \(withBar - without) px")
            if let out = ProcessInfo.processInfo.environment["FW_RENDER_DIR"] {
                let host = NSHostingView(rootView: try view(menu, palette).frame(width: MailboxColumns.detailMin)
                    .padding().background(palette.bg.color))
                host.frame = NSRect(x: 0, y: 0, width: MailboxColumns.detailMin + 32,
                                    height: max(host.fittingSize.height, 1))
                host.layoutSubtreeIfNeeded()
                if let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
                    host.cacheDisplay(in: host.bounds, to: rep)
                    try rep.representation(using: .png, properties: [:])?
                        .write(to: URL(fileURLWithPath: out).appendingPathComponent("unsubscribe-bar-\(name).png"))
                }
            }
        }
    }

    /// Hosts `SidebarView` with its own `@FocusState`, the way `RootView` does, so this file's other
    /// probes (which host a bare row) can also host a whole pane.
    private struct SidebarHost: View {
        let coordinator: MailboxCoordinator
        @FocusState private var focusedPane: MailboxPane?
        var body: some View { SidebarView(coordinator: coordinator, focusedPane: $focusedPane) }
    }

    /// The GRE-205 scope picker adds a row above Mailboxes. `MailboxColumns.sidebarMin` (150) is the
    /// column's MODELLED minimum, not what a three-column window actually reaches: measured on the real
    /// app the sidebar floors at 228 (`SidebarCollapsePolicy.swift`), so 228 is the width this probes,
    /// exactly as it is the narrowest this column is ever asked to render at.
    ///
    /// This DOES catch the class of defect an earlier version of this comment said it could not.
    /// `.menuStyle(.button)` + `.buttonStyle(.plain)` (`SidebarView.scopeMenu`) draws exactly the label
    /// view given, with no bezel of its own to clamp a title inside -- unlike a genuinely native control,
    /// truncation here is entirely ours (`.lineLimit(1)`, `.truncationMode(.middle)` on the `Text`), so a
    /// mutation that removes it, or that reaches for `.fixedSize()` again (the exact shape GRE-483
    /// shipped, and the shape a review fix wave reintroduced here while fixing A2's alignment), overflows
    /// for real: measured 2705 ink pixels past this 228pt column before the fix, with the title showing
    /// the long address below.
    ///
    /// The `.all` scope's own title ("All Accounts") is short enough that the check above alone cannot
    /// tell a truncating control from a non-truncating one -- nothing needs to give way either way. The
    /// second check narrows the scope to the account carrying a long email address, so the picker's own
    /// title becomes that address and genuinely has to compress to fit.
    func testTheScopePickerStaysInsideTheNarrowestSidebar() async throws {
        let store = try MailStore()
        try await store.upsertAccount(Account(id: Account.migratedID,
                                              email: "averyverylongaddress@somelongdomain.example.com",
                                              sortIndex: 0))
        try await store.upsertAccount(Account(id: "second",
                                              email: "anotherveryverylongaddress@somelongdomain.example.com",
                                              sortIndex: 1))
        try await store.upsertLabels([Label(id: "INBOX", name: "Inbox", type: "system"),
                                      Label(id: "INBOX", name: "Inbox", type: "system", accountId: "second")])
        let c = MailboxCoordinator(store: store, scopeDefaults: .transient())
        await c.start()
        XCTAssertTrue(ScopePicker.isDrawn(known: c.knownAccounts), "the fixture must exercise the drawn picker")

        let view = SidebarHost(coordinator: c).environment(\.palette, Palette.light)
        XCTAssertEqual(try inkBeyond(view, width: 228), 0,
                       "the sidebar drew outside a 228pt column with the scope picker showing")

        // See the doc comment above: the `.all` scope's short title cannot exercise truncation at all,
        // so narrow to the long-address account and check again.
        await c.setScope(.account(Account.migratedID))
        XCTAssertEqual(try inkBeyond(view, width: 228), 0,
                       "the sidebar drew outside a 228pt column with the picker showing a long account address")
    }

    // MARK: - Leading-edge alignment (A2, A3): does one view's leftmost ink line up with another's?
    //
    // `inkBeyond` above answers "does this overflow a boundary" from a transparent, non-clipping host.
    // Alignment is a different question -- "where does the real content start" -- and it needs the
    // REAL rendered pixels of a `List`, which `inkBeyond`'s bare `NSHostingView` cannot produce: a
    // `List`'s rows populate lazily through its AppKit-backed table view, and measured directly, a bare
    // `NSHostingView` with no window renders only the very first row or section header and nothing
    // below it, however long the run loop is pumped afterward. Wrapping the host in a real, never-shown
    // `NSWindow` is what lets AppKit populate every row before the bitmap is captured (measured: without
    // the window a 5-item, 2-section `List` rendered exactly one header and nothing else; with it, every
    // item rendered).

    /// Pumping the run loop is unavailable from an async context directly (`run(until:)` is
    /// `NS_SWIFT_UNAVAILABLE_FROM_ASYNC`); calling it through this ordinary synchronous function is the
    /// escape valve, since the restriction is about the immediate call site, not the caller's caller.
    private func pump(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    /// Renders `view` into a real, invisible window at `width` x `height` points and returns the
    /// resulting bitmap alongside the pixels-per-point SCALE that bitmap was captured at
    /// (`rep.pixelsWide / host.bounds.width`, the same formula `inkBeyond` above uses) -- callers convert
    /// a pixel column back to points by dividing by this rather than a hard-coded backing scale, so a 1x
    /// display does not silently double every alignment tolerance.
    ///
    /// See the section comment above for why the window (not a bare `NSHostingView`) is what makes a
    /// `List`'s rows actually populate. This function owns the window it creates and closes it before
    /// returning (the deferred `close()` below), matching `ListLayoutProbeTests`' own window fixture.
    /// `isReleasedWhenClosed = false` comes first: an `NSWindow` is released (deallocated) when closed by
    /// default, and closing it a second time -- or from ARC releasing a second reference after that --
    /// would then be undefined, so this opts out and lets normal ARC ownership free it once, when this
    /// function's own local `window` goes out of scope.
    private func hostInWindow<V: View>(_ view: V, width: CGFloat, height: CGFloat) throws -> (rep: NSBitmapImageRep, scale: CGFloat) {
        let host = NSHostingView(rootView: view.frame(width: width, height: height, alignment: .top))
        host.frame = NSRect(x: 0, y: 0, width: width, height: height)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        window.setIsVisible(false)
        host.layoutSubtreeIfNeeded()
        pump(0.2)   // lets the List's table view populate its rows (measured necessary; see above)
        host.layoutSubtreeIfNeeded()
        let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        return (rep, CGFloat(rep.pixelsWide) / host.bounds.width)
    }

    /// One contiguous vertical run of rows that all carry SOME ink, and the leftmost pixel column any
    /// row in that run carries it at.
    private struct InkBand { let rows: ClosedRange<Int>; let leftmostPixel: Int; var rightmostPixel: Int = 0 }

    /// Splits a bitmap into ink bands, top to bottom.
    ///
    /// "Ink" is not alpha here (the sidebar and list paint an opaque system material clear across their
    /// own width, so alpha alone cannot tell content from ground -- measured: every pixel of the sidebar
    /// reports alpha 1). Instead each row's own most-common rounded luma stands in for that row's
    /// background (whichever colour covers more of the row, which by construction is not glyph ink), and
    /// a pixel counts as ink when it deviates from that estimate by more than 0.15 luma. This also
    /// catches a SELECTED row's highlight pill (a large flat fill unlike its neighbours) as its own ink,
    /// which is why every alignment test below moves the selection away from the row it wants to
    /// measure cleanly -- confirmed necessary by rendering with the default selection left in place and
    /// finding the pill's edge instead of the icon's.
    private func inkBands(_ rep: NSBitmapImageRep) -> [InkBand] {
        // Composited over WHITE, not the raw channel values: the sidebar's own row above the `List`
        // (where the scope picker sits) paints no background of its own off-screen -- `SidebarView`'s
        // own comment records that it relies entirely on the system material NavigationSplitView applies
        // to a real sidebar column, which does not exist here -- so that region is genuinely
        // TRANSPARENT, not merely dark. A plain `redComponent`/`greenComponent`/`blueComponent` read
        // ignores alpha entirely, so a fully transparent pixel (0,0,0,0) computes the SAME luma as an
        // opaque black one, indistinguishable from `palette.text.color`'s own near-black value in light
        // mode -- measured directly: an icon pixel read (r=0.07, g=0.07, b=0.09, a=0.54) sits within
        // 0.15 of a fully-transparent row's own luma, so the icon+text never crossed the deviation
        // threshold at all, while a LIGHTER foreground (the muted chevron added alongside it) did,
        // silently shifting every test that hits this code path onto the wrong band. Every test in this
        // file renders against `Palette.light`, so compositing over white is the correct correction, not
        // a hack for one control: it is what a human looking at the real (opaque, light-mode) sidebar
        // actually sees where this bitmap has nothing painted.
        func luma(_ c: NSColor) -> CGFloat {
            let rgb = c.usingColorSpace(.deviceRGB) ?? c
            let raw = 0.299 * rgb.redComponent + 0.587 * rgb.greenComponent + 0.114 * rgb.blueComponent
            let a = rgb.alphaComponent
            return a * raw + (1 - a) * 1.0
        }
        var perRowLeftmost: [Int?] = []
        var perRowRightmost: [Int?] = []
        perRowLeftmost.reserveCapacity(rep.pixelsHigh)
        for y in 0 ..< rep.pixelsHigh {
            var lumas: [CGFloat] = []
            lumas.reserveCapacity(rep.pixelsWide)
            for x in 0 ..< rep.pixelsWide { lumas.append(luma(rep.colorAt(x: x, y: y) ?? .clear)) }
            var counts: [Int: Int] = [:]
            for l in lumas { counts[Int((l * 50).rounded()), default: 0] += 1 }
            guard let (bgKey, _) = counts.max(by: { $0.value < $1.value }) else {
                perRowLeftmost.append(nil); perRowRightmost.append(nil); continue
            }
            let bg = CGFloat(bgKey) / 50
            perRowLeftmost.append(lumas.firstIndex(where: { abs($0 - bg) > 0.15 }))
            perRowRightmost.append(lumas.lastIndex(where: { abs($0 - bg) > 0.15 }))
        }
        var bands: [InkBand] = []
        var start: Int?
        var leftmost = Int.max, rightmost = -1
        for (y, x) in perRowLeftmost.enumerated() {
            if let x {
                if start == nil { start = y }
                leftmost = min(leftmost, x)
                rightmost = max(rightmost, perRowRightmost[y] ?? x)
            } else if let s = start {
                bands.append(InkBand(rows: s ... (y - 1), leftmostPixel: leftmost, rightmostPixel: rightmost))
                start = nil
                leftmost = Int.max; rightmost = -1
            }
        }
        if let s = start {
            bands.append(InkBand(rows: s ... (perRowLeftmost.count - 1), leftmostPixel: leftmost, rightmostPixel: rightmost))
        }
        return bands
    }

    // `testTheScopePickerAlignsWithTheSidebarRowIcons` measured the PINNED picker's hand-set padding
    // against the rows' icons. Since 2026-12-04 the picker is the list's first row and takes the row
    // inset every row takes, so there is no padding of its own to drift. The test cannot follow it: its
    // split-view host draws the list blank offscreen once the picker leaves macOS 26's bar, and the
    // plain window host draws a different list style. Checked live on the MacBook instead (2026-12-04).

    /// Nested labels draw as Gmail's do (2026-11-24): "Lisbon" sits indented under "Travel", titled
    /// by its own part of the name, and further right than a label with no parent ("Work").
    func testANestedLabelIsIndentedUnderItsParent() async throws {
        let s = try MailStore()
        try await s.upsertLabels([
            Label(id: "L_t", name: "Travel", type: "user", bgColor: "#4986e7"),
            Label(id: "L_l", name: "Travel/Lisbon", type: "user", bgColor: "#4986e7"),
            Label(id: "L_w", name: "Work", type: "user", bgColor: "#16a765"),
        ])
        let c = MailboxCoordinator(store: s, flush: NoFlush())
        await c.start()
        await c.select(item: .allMail)   // no label row selected, so each row measures as plain ink
        let (rep, scale) = try hostInWindow(SidebarHost(coordinator: c).environment(\.palette, Palette.light),
                                            width: 240, height: 320)
        if let out = ProcessInfo.processInfo.environment["FW_RENDER_DIR"] {
            try rep.representation(using: .png, properties: [:])?
                .write(to: URL(fileURLWithPath: out).appendingPathComponent("nested-labels.png"))
        }
        // Bands: "Mailboxes", All Mail, "Labels", Travel, Lisbon, Work.
        let bands = inkBands(rep)
        guard bands.count >= 6 else { return XCTFail("expected 6 bands, got \(bands.count)") }
        let lisbon = CGFloat(bands[bands.count - 2].leftmostPixel) / scale
        let work = CGFloat(bands[bands.count - 1].leftmostPixel) / scale
        XCTAssertGreaterThan(lisbon, work + 6, "Lisbon starts at \(lisbon)pt, Work at \(work)pt: the child must be indented")
    }

    /// The status bar's text is centred in the sidebar (founder, 2026-11-04, as Apple Mail and another Mac mail app
    /// do), replacing A3's alignment with the rows' icons.
    ///
    /// A real archive is run to give the bar something to say, the same fixture shape `TriageTests`
    /// uses; `statusMessage` is `private(set)`, so a genuine triage action is the way to set it.
    func testTheStatusBarTextIsCentredInTheSidebar() async throws {
        let s = try MailStore()
        try await s.upsertLabels([Label(id: "INBOX", name: "INBOX", type: "system")])
        try await s.upsertThreads([Thread(id: "t1")])
        try await s.upsertMessages([Message(id: "m1", threadId: "t1", sender: "a@b.com",
                                            subject: "S", internalDate: Date(timeIntervalSince1970: 1))])
        try await s.upsertMessageLabels([MessageLabel(messageId: "m1", labelId: "INBOX")])
        let c = MailboxCoordinator(store: s, flush: NoFlush())
        await c.start()
        await c.archive(.thread("t1"))
        XCTAssertEqual(c.statusLine, "Archived", "the fixture must exercise a rendered status line")
        // `start()` selects Inbox by default; move off it so its row renders unselected (see
        // `inkBands`'s doc comment on why a selected row cannot be measured this way).
        await c.select(item: .allMail)

        let view = SidebarHost(coordinator: c).environment(\.palette, Palette.light)
        let (rep, scale) = try hostInWindow(view, width: 240, height: 400)
        let bands = inkBands(rep)
        // No scope picker with one account, so band[0] is the "Mailboxes" header and band[1] is Inbox;
        // the status bar is pinned to the bottom of the frame by its own `.overlay(alignment: .bottom)`
        // and is therefore the LAST band regardless of how many rows precede it.
        guard bands.count > 2 else {
            XCTFail("expected a header band, an Inbox row band and a status bar band, got \(bands.count)")
            return
        }
        let bar = bands[bands.count - 1]
        let left = CGFloat(bar.leftmostPixel) / scale
        let right = CGFloat(rep.pixelsWide - 1 - bar.rightmostPixel) / scale
        XCTAssertEqual(left, right, accuracy: 2, "the status bar's text sits \(left)pt from the left, \(right)pt from the right")
    }

    /// A3, message-list half: `RootView` overlays `MailboxStatusBar` on `MailListView` itself whenever
    /// the sidebar is not on screen (below 760pt, or ⌃⌘S) -- this hosts that SAME composition, coordinator
    /// and overlay both, rather than `MailListView` alone, so the test exercises exactly what a narrow
    /// window shows.
    private struct MailListWithStatusBarHost: View {
        let coordinator: MailboxCoordinator
        let leadingInset: CGFloat
        @FocusState private var focusedPane: MailboxPane?
        var body: some View {
            MailListView(coordinator: coordinator, focusedPane: $focusedPane)
                .overlay { MailboxStatusBar(coordinator: coordinator, leadingInset: leadingInset) }
        }
    }

    /// One unread inbox message, so the list shows a row with its unread dot -- the content leading
    /// edge A3 must align the status bar's text with.
    private func oneUnreadRowStore() async throws -> MailStore {
        let s = try MailStore()
        try await s.upsertLabels([Label(id: "INBOX", name: "INBOX", type: "system"),
                                  Label(id: "UNREAD", name: "UNREAD", type: "system")])
        try await s.upsertThreads([Thread(id: "t1")])
        try await s.upsertMessages([Message(id: "m1", threadId: "t1", sender: "a@b.com",
                                            subject: "Subject line", internalDate: Date(timeIntervalSince1970: 1))])
        try await s.upsertMessageLabels([MessageLabel(messageId: "m1", labelId: "INBOX"),
                                         MessageLabel(messageId: "m1", labelId: "UNREAD")])
        return s
    }

    /// The same, in the OTHER home `MailboxStatusBar` has (`RootView`, when the sidebar has collapsed):
    /// centred over the message list (founder, 2026-11-04).
    func testTheStatusBarTextIsCentredInTheMessageList() async throws {
        let s = try await oneUnreadRowStore()
        let c = MailboxCoordinator(store: s, flush: NoFlush())
        await c.start()
        XCTAssertEqual(c.list.rows.count, 1, "the fixture must exercise a rendered row")
        await c.archive(.thread("t1"))
        XCTAssertEqual(c.statusLine, "Archived", "the fixture must exercise a rendered status line")

        // A second, unarchived row so the list still shows content (an unread dot) to align against
        // after the first one leaves the Inbox.
        try await s.upsertThreads([Thread(id: "t2")])
        try await s.upsertMessages([Message(id: "m2", threadId: "t2", sender: "a@b.com",
                                            subject: "Second", internalDate: Date(timeIntervalSince1970: 2))])
        try await s.upsertMessageLabels([MessageLabel(messageId: "m2", labelId: "INBOX"),
                                         MessageLabel(messageId: "m2", labelId: "UNREAD")])
        await c.select(item: .systemLabel(id: "INBOX", name: "Inbox"))
        XCTAssertEqual(c.list.rows.count, 1, "the fixture must have exactly one row to measure")

        let view = MailListWithStatusBarHost(coordinator: c, leadingInset: MailboxColumns.listContentLeading)
            .environment(\.palette, Palette.light)
        let (rep, scale) = try hostInWindow(view, width: 320, height: 200)
        let bands = inkBands(rep)
        // The row is the first band; the status bar is pinned to the bottom of the frame by its own
        // `.overlay(alignment: .bottom)` and is therefore the LAST band.
        guard bands.count > 1 else {
            XCTFail("expected a row band and a status bar band, got \(bands.count)")
            return
        }
        let bar = bands[bands.count - 1]
        let left = CGFloat(bar.leftmostPixel) / scale
        let right = CGFloat(rep.pixelsWide - 1 - bar.rightmostPixel) / scale
        XCTAssertEqual(left, right, accuracy: 2, "the status bar's text sits \(left)pt from the left, \(right)pt from the right")
    }

    // MARK: Settings (founder, 2026-11-04)

    /// `view` drawn at `width` x `height` in light mode, settled, with the lowest row of ink at or
    /// right of `fromX` (points from the top) and the bitmap. White background, so "ink" is anything
    /// not white.
    /// `ignoringBottom` skips a band pinned to the bottom edge (Vacation's Save footer and its rule),
    /// which follows the render's height rather than the form's.
    private func settingsRender<V: View>(_ view: V, width: CGFloat, height: CGFloat, fromX: CGFloat = 0,
                                         ignoringBottom: CGFloat = 0, png name: String? = nil) throws -> CGFloat {
        let host = NSHostingView(rootView: view
            .environment(\.palette, .light)
            .environment(\.colorScheme, .light)
            .frame(width: width, height: height)
            .background(Color.white))
        host.appearance = NSAppearance(named: .aqua)
        host.frame = NSRect(x: 0, y: 0, width: width, height: height)
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))   // let selection and tasks settle
        host.layoutSubtreeIfNeeded()
        let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        if let name, let out = ProcessInfo.processInfo.environment["FW_RENDER_DIR"] {
            try rep.representation(using: .png, properties: [:])?
                .write(to: URL(fileURLWithPath: out).appendingPathComponent("\(name).png"))
        }
        let scale = CGFloat(rep.pixelsWide) / width
        let x0 = Int(fromX * scale)
        for y in stride(from: rep.pixelsHigh - 1 - Int(ignoringBottom * scale), through: 0, by: -1) {
            for x in x0 ..< rep.pixelsWide {
                guard let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { continue }
                if c.redComponent < 0.9 || c.greenComponent < 0.9 || c.blueComponent < 0.9 {
                    return CGFloat(y) / scale
                }
            }
        }
        return 0
    }

    private func accountsFixture() async throws -> AccountsSettingsModel {
        let s = try MailStore()
        // Contacts on but not granted, so the form draws a note under it: the tallest form there is.
        try await s.upsertAccount(Account(id: "a", email: "lee@greystoneco.example", sortIndex: 0,
                                          enabledServices: "contacts"))
        try await s.upsertAccount(Account(id: "b", email: String(repeating: "averyverylongname", count: 4)
                                              + "@subdomain.example.com", sortIndex: 1))
        // Categorized Inbox on, so Inbox Categories draws its four tabs (shown only while it is on,
        // 2026-12-04): its tallest form.
        try await s.saveAccountSetup(id: "a", nickname: nil, categorizedInbox: true,
                                     splitCategories: Set(MailCategory.splittable), completedAt: Date())
        let m = AccountsSettingsModel(store: s, accounts: NoAccountManagement())
        await m.load()
        await m.select(id: "a")
        XCTAssertEqual(m.rows.first(where: { $0.id == "a" })?.serviceNotes[.contacts],
                       "Google did not grant access.")
        return m
    }

    /// The Accounts tab at its own width: nothing draws outside it, and the whole form (down to the
    /// Reset Local Copy caption) fits its height, so nothing hides below the fold. Headless, the
    /// account LIST does not draw (an AppKit table); the form beside it does.
    func testTheAccountsPaneFitsItsWidthAndHeight() async throws {
        let m = try await accountsFixture()
        let pane = AccountsSettingsPane(model: m, selection: "a")
        let width = AccountsSettingsPane.width, height = AccountsSettingsPane.height
        XCTAssertEqual(try inkBeyond(pane.environment(\.palette, .light).frame(height: height), width: width), 0,
                       "the Accounts pane drew outside its \(width)pt width")
        _ = try settingsRender(pane, width: width, height: height, png: "settings-accounts-light")
        // Drawn much taller, the form's last ink must still land inside the pane's own height.
        let lowest = try settingsRender(pane, width: width, height: height + 600,
                                        fromX: AccountsSettingsPane.listWidth + 2)
        XCTAssertGreaterThan(lowest, 400, "the form did not draw; the check would pass vacuously")
        XCTAssertLessThan(lowest, height - 8, "the Accounts form runs to \(lowest)pt, past the pane's \(height)")
    }

    /// The Inbox Categories and Vacation sub-tabs (founder, 2026-12-01) fit the same pane. Vacation is
    /// drawn at its tallest: on, with a last day, so both date rows and the Save footer show.
    func testTheAccountSubTabsFitThePane() async throws {
        let m = try await accountsFixture()
        let width = AccountsSettingsPane.width, height = AccountsSettingsPane.height
        let categories = AccountsSettingsPane(model: m, selection: "a", section: .categories)
        _ = try settingsRender(categories, width: width, height: height, png: "settings-accounts-categories-light")
        let lowestCategories = try settingsRender(categories, width: width, height: height + 600,
                                                  fromX: AccountsSettingsPane.listWidth + 2)
        XCTAssertGreaterThan(lowestCategories, 200, "the categories did not draw")
        XCTAssertLessThan(lowestCategories, height - 8)

        let on = VacationAutoReply(enabled: true, subject: "Away", body: "Back Monday.",
                                   start: Date(timeIntervalSince1970: 1_800_000_000),
                                   end: Date(timeIntervalSince1970: 1_800_600_000))
        let responder = OneResponder(reply: on)
        let vacationModel = VacationModel()
        await vacationModel.selectAccount("a", from: responder)
        let vacation = AccountsSettingsPane(model: m, vacation: responder, vacationModel: vacationModel,
                                            selection: "a", section: .vacation)
        _ = try settingsRender(vacation, width: width, height: height, png: "settings-accounts-vacation-light")
        // The Save footer is pinned to the bottom, so it is skipped; what must fit is the form above it,
        // with room for the footer's own band.
        let footer: CGFloat = 64
        let lowestVacation = try settingsRender(vacation, width: width, height: height + 600,
                                                fromX: AccountsSettingsPane.listWidth + 2, ignoringBottom: footer)
        XCTAssertGreaterThan(lowestVacation, 400, "the responder did not draw")
        XCTAssertLessThan(lowestVacation, height - footer, "Vacation's form runs to \(lowestVacation)pt, into the footer")
    }

    /// Signatures with five addresses, each signed (founder, 2026-12-01: it scrolled at 560 pt), fits its
    /// tab without scrolling.
    func testSignaturesWithFiveAddressesFitsItsTab() async throws {
        let pane = SignatureSettingsPane(sendAs: FiveAddresses(), store: nil,
                                         accounts: [Account(id: "a", email: "pat_quinn@gmail.com", sortIndex: 0)],
                                         identities: try await FiveAddresses().addresses(accountId: "a"))
        let width = SettingsAccountColumns<EmptyView>.width, height = SignatureSettingsPane.height
        _ = try settingsRender(pane, width: width, height: height, png: "settings-signatures-light")
        let lowest = try settingsRender(pane, width: width, height: height + 600,
                                        fromX: AccountsSettingsPane.listWidth + 2)
        XCTAssertGreaterThan(lowest, 400, "the addresses did not draw")
        XCTAssertLessThan(lowest, height - 24, "Signatures runs to \(lowest)pt, within 24pt of its \(height)pt tab")
    }

    private struct FiveAddresses: SendAsListing {
        func addresses(accountId: String) async throws -> [SendAsIdentity] {
            ["pat_quinn@gmail.com", "lee@greystoneco.example", "lee.lane@alumni.business-school.example",
             "lee_longhandl@gmail.com", "llane@mba2019.school.example"].enumerated().map { i, email in
                SendAsIdentity(email: email, signatureHTML: "<div><b>Lee Wang</b></div><div>Greenwich Steps</div>",
                               isPrimary: i == 0)
            }
        }
        func freshAddresses(accountId: String) async throws -> [SendAsIdentity] { try await addresses(accountId: accountId) }
    }

    private struct OneResponder: VacationResponding {
        let reply: VacationAutoReply
        func get(accountId: String) async throws -> VacationAutoReply { reply }
        func update(_ reply: VacationAutoReply, accountId: String) async throws -> VacationAutoReply { reply }
    }

    // MARK: GRE-556, each account's own state

    /// `view` drawn at `width` x `height` in the given appearance, saved as `name`.png under
    /// FW_RENDER_DIR when it is set.
    private func appearanceRender<V: View>(_ view: V, width: CGFloat, height: CGFloat, dark: Bool,
                                           png name: String) throws {
        let host = NSHostingView(rootView: view
            .environment(\.palette, dark ? .dark : .light)
            .environment(\.colorScheme, dark ? .dark : .light)
            .frame(width: width, height: height)
            .background(Color(nsColor: .windowBackgroundColor)))
        host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        host.frame = NSRect(x: 0, y: 0, width: width, height: height)
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        host.layoutSubtreeIfNeeded()
        let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        if let out = ProcessInfo.processInfo.environment["FW_RENDER_DIR"] {
            try rep.representation(using: .png, properties: [:])?
                .write(to: URL(fileURLWithPath: out).appendingPathComponent("\(name).png"))
        }
    }

    /// Two accounts, one downloading and one signed out with an address far longer than the form.
    private func syncStateFixture() async throws -> AccountsSettingsModel {
        let s = try MailStore()
        try await s.upsertAccount(Account(id: "a", email: "lee@greystoneco.example", sortIndex: 0,
                                          enabledServices: "contacts"))
        try await s.upsertAccount(Account(id: "b", email: String(repeating: "averyverylongname", count: 4)
                                              + "@subdomain.example.com", sortIndex: 1))
        let failures = [AccountSyncFailure(accountId: "b", email: nil, message: "", needsSignIn: true)]
        let m = AccountsSettingsModel(store: s, accounts: NoAccountManagement(),
                                      currentFailures: { failures },
                                      currentBackfill: { ["a": BackfillProgress(done: 31_200, total: 134_003)] })
        await m.load()
        return m
    }

    /// The state line beside the address in the account's detail: inside the pane's width, and the
    /// whole form (one section taller now) still inside its height, for the downloading account and
    /// for the signed-out one whose long address shares its line with Sign In Again.
    func testTheAccountsPaneStateLineFits() async throws {
        let width = AccountsSettingsPane.width, height = AccountsSettingsPane.height
        for id in ["a", "b"] {
            // A model per account: a pane rendered earlier keeps selecting its own account meanwhile.
            let m = try await syncStateFixture()
            await m.select(id: id)
            XCTAssertEqual(m.detail?.accountID, id, "the fixture must show account \(id)'s form")
            let pane = AccountsSettingsPane(model: m, selection: id)
            XCTAssertEqual(try inkBeyond(pane.environment(\.palette, .light).frame(height: height), width: width), 0,
                           "account \(id): the Accounts pane drew outside its \(width)pt width")
            let lowest = try settingsRender(pane, width: width, height: height + 600,
                                            fromX: AccountsSettingsPane.listWidth + 2)
            XCTAssertGreaterThan(lowest, 400, "the form did not draw; the check would pass vacuously")
            XCTAssertLessThan(lowest, height - 8, "account \(id): the form runs to \(lowest)pt, past \(height)")
            for dark in [false, true] {
                try appearanceRender(pane, width: width, height: height, dark: dark,
                                     png: "gre-556-accounts-\(id == "a" ? "downloading" : "signed-out")-\(dark ? "dark" : "light")")
            }
        }
    }

    /// The list's row in every state, at the list's own width: one line under the address, never
    /// pushing Sign In Again out. Rendered alone, since the list (an AppKit table) does not draw headlessly.
    func testTheAccountRowFitsTheListInEveryState() throws {
        typealias Row = AccountsSettingsModel.Row
        let long = String(repeating: "averyverylongname", count: 4) + "@subdomain.example.com"
        let rows: [(Row, Bool)] = [
            (Row(id: "1", title: "Work", address: "lee@greystoneco.example", state: .syncing(done: 31_200, total: 134_003)), false),
            (Row(id: "2", title: "lee@greystoneco.example", address: "lee@greystoneco.example", state: .upToDate), false),
            (Row(id: "3", title: long, address: long, state: .offline), false),
            (Row(id: "4", title: long, address: long, state: .failed("Gmail: Backend Error")), false),
            (Row(id: "5", title: long, address: long, state: .needsSignIn), false),
            (Row(id: "6", title: long, address: long, state: .needsSignIn), true),
        ]
        let width = AccountsSettingsPane.listWidth - 20   // the List's own insets
        let stack = VStack(alignment: .leading, spacing: Space.s2) {
            ForEach(rows, id: \.0.id) { row, signingIn in
                AccountRow(row: row, signingIn: signingIn, signInAgain: {}, cancel: {})
            }
        }
        for dark in [false, true] {
            XCTAssertEqual(try inkBeyond(stack.environment(\.palette, dark ? .dark : .light), width: width), 0,
                           "\(dark ? "dark" : "light"): an account row drew outside the \(width)pt list")
            try appearanceRender(stack.padding(10), width: width + 20, height: 330, dark: dark,
                                 png: "gre-556-rows-\(dark ? "dark" : "light")")
        }
    }

    /// General and Viewing (founder, 2026-12-01) each fit the height their tab gives them
    /// with room to spare, so none scrolls.
    func testTheGeneralViewingAndComposingPanesFitTheirTabs() throws {
        let mac = MacContactsSetting(access: DeniedAccess(), defaults: UserDefaults(suiteName: "gen-\(UUID())")!)
        // GRE-655: General with its Other apps section, as the app builds it.
        let scripting = ScriptingSettings(consent: ScriptingConsent(store: NoScriptingSwitches(), auth: NoDeviceOwnerAuth()),
                                          toolPath: "/Applications/Farnsworth.app/Contents/Helpers/farnsworth",
                                          agentInstructions: URL(fileURLWithPath: "/Applications/Farnsworth.app/Contents/Resources/AGENTS.md"))
        // A build that cannot protect its queue says so in one more sentence (fix round M5).
        let unprotected = ScriptingSettings(consent: scripting.consent, toolPath: scripting.toolPath,
                                            agentInstructions: scripting.agentInstructions, queueProtected: false)
        let panes: [(String, AnyView, CGFloat)] = [
            ("general", AnyView(GeneralSettingsPane(mac: mac, scripting: scripting).belowToolbar()), SettingsView.generalHeight),
            ("general-unprotected", AnyView(GeneralSettingsPane(mac: mac, scripting: unprotected).belowToolbar()),
             SettingsView.generalHeight),
            ("viewing", AnyView(ViewingSettingsPane(store: nil).belowToolbar()), SettingsView.viewingHeight),
            ("notifications", AnyView(NotificationSettingsPane().belowToolbar()), SettingsView.notificationsHeight),
        ]
        for (name, pane, tab) in panes {
            _ = try settingsRender(pane, width: SettingsView.width, height: tab, png: "settings-\(name)-light")
            let lowest = try settingsRender(pane, width: SettingsView.width, height: tab + 600)
            XCTAssertGreaterThan(lowest, 30, "\(name): the form did not draw; the check would pass vacuously")
            // Real slack, not a few points: the live window draws a little taller than this render
            // (founder, 2026-12-01: General fit here by 5 pt and scrolled on the Mac).
            print("settings-fit \(name) lowest=\(lowest) tab=\(tab)")
            XCTAssertLessThan(lowest, tab - 24, "\(name)'s form runs to \(lowest)pt, within 24pt of its \(tab)pt tab")
        }
    }
}
