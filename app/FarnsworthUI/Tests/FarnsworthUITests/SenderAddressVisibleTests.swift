import XCTest
import SwiftUI
import AppKit
import MailStore
@testable import FarnsworthUI

/// The open message's header shows the sender's REAL address at every width (review 2026-12-18, 7 #3).
/// The name is the sender's own text, so it may say anything, another address included.
///
/// "Visible" is checked by drawing the header twice with addresses that differ only in two swapped
/// letters, at the start, the middle and the end. Where the address is cut, both drawings are the same.
@MainActor
final class SenderAddressVisibleTests: XCTestCase {
    /// The narrowest pane, two ordinary ones, and a wide one.
    private let widths: [CGFloat] = [MailboxColumns.detailMin, 420, 620, 900]
    private let bankName = "Chase Fraud Alerts Important notice about your account, please read it today"

    /// Looks like an address and is not one the pattern knows (U+0701, a Syriac full stop), so the header
    /// draws it as a name. The layout alone has to keep the real address readable.
    private let missedLookAlike = "ceo@bank\u{0701}com Important notice about your account, please read it today"

    private func header(name: String, address: String, palette: Palette) throws -> some View {
        let m = ReadingMessage(id: "m1", accountId: Account.migratedID, sender: name,
                               // Fixed: it seeds the avatar's color, which would tell two addresses
                               // apart on its own and hide a cut one.
                               senderAddress: "avatar@example.com", senderAddressDisplay: address,
                               date: "Dec 18, 2026 at 11:16\u{202F}AM", dateCompact: "12/18/26",
                               snippet: "x", isUnread: false, isStarred: false, isSent: false,
                               isDraft: false, isInTrash: false,
                               to: [Person(name: "Lee Park", address: "lee@example.com")], cc: [], bcc: [],
                               body: .plain(visible: "Hello,", quoted: nil), attachments: [],
                               isInSpam: false, hasRemoteImages: false, imagePolicy: .embeddedOnly)
        return MessageView(message: m, store: try MailStore(), onCollapse: {}, onToggleStar: {}, menu: .none,
                           onLoadImages: {}, onAlwaysLoadImages: {}, onNotSpam: {},
                           onNewMessageTo: { _ in }, onSearchFor: { _ in }, onAttachmentAlert: { _ in })
            .background(palette.surface.color)
            .environment(\.palette, palette)
    }

    private func draw<V: View>(_ view: V, width: CGFloat, dark: Bool) throws -> NSBitmapImageRep {
        let host = NSHostingView(rootView: view.frame(width: width))
        host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        host.frame = NSRect(x: 0, y: 0, width: width, height: max(host.fittingSize.height, 1))
        host.layoutSubtreeIfNeeded()
        let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        return rep
    }

    private func pixels(name: String, address: String, width: CGFloat, dark: Bool) throws -> Data {
        let view = try header(name: name, address: address, palette: dark ? .dark : .light)
        return try XCTUnwrap(draw(view, width: width, dark: dark).tiffRepresentation)
    }

    func testEveryPartOfTheAddressShowsAtEveryWidth() throws {
        XCTAssertNotNil(SenderIdentity.headerName(name: missedLookAlike, address: "x@evil.example"),
                        "fixture premise: the pattern misses this one, so only the layout is being tested")
        let real = "ab-support.team+cd@mail.notices.exampleef"
        for dark in [false, true] {
            for width in dark ? [MailboxColumns.detailMin] : widths {   // the layout is the same; one width proves dark
                for name in ["Dana Park", bankName, String(repeating: "W", count: 400), missedLookAlike, "\u{202E}" + bankName] {
                    let drawn = try pixels(name: name, address: real, width: width, dark: dark)
                    XCTAssertEqual(drawn, try pixels(name: name, address: real, width: width, dark: dark),
                                   "fixture premise: the same header draws the same pixels")
                    for (part, pair, swapped) in [("start", "ab-", "ba-"), ("middle", "+cd", "+dc"), ("end", "ef", "fe")] {
                        let other = part == "end" ? String(real.dropLast(2)) + swapped
                            : real.replacingOccurrences(of: pair, with: swapped)
                        XCTAssertNotEqual(drawn, try pixels(name: name, address: other, width: width, dark: dark),
                                          "the \(part) of the address is cut at \(width) pt (dark: \(dark)) after the name \(name.prefix(20))")
                    }
                }
            }
        }
    }

    /// An address too long for any header still shows both ends: the domain is what tells them apart.
    func testAnEndlessAddressStillShowsItsDomain() throws {
        let long = "ab" + String(repeating: "security.paypal.com-", count: 20) + "@evil.exampleef"
        let drawn = try pixels(name: bankName, address: long, width: MailboxColumns.detailMin, dark: false)
        XCTAssertNotEqual(drawn, try pixels(name: bankName, address: String(long.dropLast(2)) + "fe",
                                            width: MailboxColumns.detailMin, dark: false))
        let rep = try draw(header(name: bankName, address: long, palette: .light), width: MailboxColumns.detailMin, dark: false)
        XCTAssertLessThan(rep.size.height, 260, "the address may not take over the header")
    }

    /// A name holding somebody else's address is not shown as a name: the real address stands alone.
    func testANameCarryingAnotherAddressGivesWayToTheRealOne() {
        let real = "x@evil.example"
        for name in ["Chase Fraud Alerts <alerts@chase.example> Important notice about your account",
                     "alerts@chase.example", "(alerts@chase.example)", "'alerts@chase.example' via Team",
                     "ALERTS@CHASE.EXAMPLE", "alerts\u{FF20}chase.example", "alerts\u{FE6B}chase.example",
                     "x@evil.example.com", "support x@evil.example alerts@chase.example"] {
            XCTAssertEqual(SenderIdentity.headerName(name: name, address: real), nil, name)
        }
        for name in ["Dana Park", "Sales @ Acme", "Team@Work", "x@evil.example", "X@Evil.Example", "Dana (x@evil.example)",
                     "@dana", "Version 2.0"] {
            XCTAssertEqual(SenderIdentity.headerName(name: name, address: real), name)
        }
        XCTAssertEqual(SenderIdentity.headerName(name: "alerts@chase.example", address: ""), "alerts@chase.example",
                       "with no address to show instead, the header keeps what it has")
    }

    /// Disguises that look the same on screen: invisible characters beside the "@" or the dot, other
    /// dots, and letters written as one character with a mark.
    func testADisguisedAddressIsStillSeenAsOne() {
        for name in ["ceo@\u{200D}bank.com", "ceo@\u{FE0F}bank.com", "ceo@bank.\u{200C}com", "ceo@bank\u{FF0E}com",
                     "ceo@bank\u{2024}com", "ceo@bank\u{3002}com", "ceo@bank\u{FF61}com", "ceo@bank\u{FE52}com",
                     "ceo\u{200B}@\u{2060}bank\u{FEFF}.com", "ceo@\u{034F}bank.com", "ceo@\u{E0100}bank.com",
                     "ceo@\u{3164}bank.com", "ceo@\u{0301}bank.com", "ceo@bank.\u{0301}com", "ceo@\u{00AD}bank.com",
                     "\u{FF43}\u{FF45}\u{FF4F}\u{FF20}\u{FF42}ank\u{FF0E}com", "Dana \u{2068}ceo@bank.com\u{2069}",
                     "ceo@bank\u{0007}.com"] {
            XCTAssertNil(SenderIdentity.headerName(name: name, address: "x@evil.example"), name.debugDescription)
        }
        // The same disguise of the REAL address is not somebody else's.
        XCTAssertNotNil(SenderIdentity.headerName(name: "X@evil\u{FF0E}example", address: "x@evil.example"))
        XCTAssertNotNil(SenderIdentity.headerName(name: "x@evil.example", address: "x@\u{200D}evil.example"))
    }

    /// The pattern works on a copy: what is shown is what the sender wrote, to the scalar.
    func testOrdinaryNamesShowExactlyAsWritten() {
        for name in ["Sales @ Acme", "J. Smith", "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467} The Parks", "Dana \u{2764}\u{FE0F}",
                     "\u{0639}\u{0644}\u{06CC}\u{200C}\u{0631}\u{0636}\u{0627}", "\u{0915}\u{094D}\u{200D}\u{0937}",
                     "Jose\u{0301} N\u{FA}n\u{303}ez", "\u{FF21}\u{FF23}\u{FF2D}\u{FF25}", "\u{05D3}\u{05E0}\u{05D4}\u{200F} (Dana)",
                     "\u{682A}\u{5F0F}\u{4F1A}\u{793E}\u{3002}"] {
            let shown = SenderIdentity.headerName(name: name, address: "x@evil.example")
            XCTAssertEqual(shown.map { Array($0.unicodeScalars) }, Array(name.unicodeScalars), name.debugDescription)
        }
    }

    /// An override or isolate left open in a name reorders whatever follows it in the same text: the
    /// tooltip and the printed header put the address there. And "moc.knab@oec" turned around reads as
    /// a bank's address.
    func testANameCannotReorderTheAddressBesideIt() {
        let bidi = "\u{202A}\u{202B}\u{202C}\u{202D}\u{202E}\u{2066}\u{2067}\u{2068}\u{2069}"
        for c in bidi.unicodeScalars {
            let name = "\(Character(c))moc.knab@oec"
            XCTAssertEqual(SenderIdentity.headerName(name: name, address: "x@evil.example"), "moc.knab@oec")
            XCTAssertEqual(SenderIdentity.tooltip(name: name, address: "x@\(Character(c))evil.example")
                .unicodeScalars.filter(bidi.unicodeScalars.contains).count, 0)
        }
        XCTAssertEqual(SenderIdentity.tooltip(name: "Doe, Jane", address: "j@example.com"), "\"Doe, Jane\" <j@example.com>")
    }

    /// Marks stacked under a letter hang far below its line. They may not draw over the address there.
    func testStackedMarksInANameDoNotCoverTheAddressUnderIt() throws {
        let marks = String(repeating: "\u{0316}\u{0323}\u{0331}", count: 40)
        func lower(_ name: String) throws -> [NSColor] {
            let rep = try draw(header(name: name, address: "x@evil.example", palette: .light),
                               width: MailboxColumns.detailMin, dark: false)
            let scale = CGFloat(rep.pixelsHigh) / rep.size.height
            // From just under the name's own line, the left part, where the marks hang.
            return (Int(28 * scale)..<Int(60 * scale)).flatMap { y in
                (Int(44 * scale)..<Int(160 * scale)).compactMap { rep.colorAt(x: $0, y: y) }
            }
        }
        let plain = try lower("Dana Park the Second of That Name"), stacked = try lower("D\(marks)ana Park the Second of That Name")
        XCTAssertTrue(plain.contains { $0.brightnessComponent < 0.6 }, "fixture premise: the address is drawn here")
        XCTAssertEqual(plain.count, stacked.count)
        XCTAssertEqual(zip(plain, stacked).filter { $0 != $1 }.count, 0, "the name drew over the address")
    }

    /// Pictures for the review, only when asked.
    func testRenderTheSenderLine() throws {
        guard let out = ProcessInfo.processInfo.environment["FW_RENDER_DIR"] else {
            throw XCTSkip("a picture only: set FW_RENDER_DIR")
        }
        let cases = [("Dana Park", "dana.park@example.com"), (bankName, "x@evil.example"),
                     ("The Very Long Weekly Newsletter Name", "newsletter-noreply+weekly@marketing.list.example.com"),
                     (missedLookAlike, "x@evil.example"), ("\u{202E}" + bankName, "x@evil.example"),
                     ("Zo" + String(repeating: "\u{0335}\u{0316}\u{0323}\u{0331}", count: 12) + "e Park", "x@evil.example"),
                     ("Chase Fraud Alerts <alerts@chase.example> Important notice", "x@evil.example"),
                     (bankName, "ab" + String(repeating: "security.paypal.com-", count: 20) + "@evil.example")]
        for (dark, palette) in [(false, Palette.light), (true, Palette.dark)] {
            let sheet = HStack(alignment: .top, spacing: 20) {
                ForEach([MailboxColumns.detailMin, 420, 620], id: \.self) { width in
                    VStack(alignment: .leading, spacing: 14) {
                        ForEach(Array(cases.enumerated()), id: \.offset) { _, c in
                            try? self.header(name: c.0, address: c.1, palette: palette)
                        }
                    }.frame(width: width)
                }
            }.padding(20).background(palette.bg.color)
            let width = MailboxColumns.detailMin + 420 + 620 + 80
            let rep = try draw(sheet, width: width, dark: dark)
            try rep.representation(using: .png, properties: [:])?
                .write(to: URL(fileURLWithPath: out).appendingPathComponent("sender-line-\(dark ? "dark" : "light").png"))
        }
    }
}
