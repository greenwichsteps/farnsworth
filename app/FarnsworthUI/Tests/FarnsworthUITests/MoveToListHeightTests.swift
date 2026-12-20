import XCTest
import SwiftUI
import AppKit
@testable import FarnsworthUI
import MailStore

/// The Move to popover must not change size as you type (founder-reported, 2026-09-21).
///
/// An `NSPopover` sizes to its content when presented and will shrink with it, but it does NOT grow
/// back, so filtering down to "No matches" and clearing the field left a box too small for the list it
/// was showing again. The list therefore reserves the height of the UNFILTERED set. This measures the
/// real view rather than trusting that, because the mechanism is a hidden layout-driving subtree and
/// deleting it would look harmless.
@MainActor
final class MoveToListHeightTests: XCTestCase {
    private struct Host: View {
        let all: (labels: [MoveDestination], mailboxes: [MoveDestination])
        let query: String
        @State private var text: String
        @FocusState private var focused: Bool

        init(all: (labels: [MoveDestination], mailboxes: [MoveDestination]), query: String) {
            self.all = all
            self.query = query
            _text = State(initialValue: query)
        }

        var body: some View {
            MoveToList(all: all,
                       labels: MoveDestinations.matching(all.labels, query: query),
                       mailboxes: MoveDestinations.matching(all.mailboxes, query: query),
                       query: $text, filterFocused: $focused) { _ in }
                .environment(\.palette, Palette.light)
        }
    }

    private func height(query: String) -> CGFloat {
        let all = MoveDestinations.sections(
            labels: [("W", "Client Work"), ("P", "Personal"), ("M", "Mercury"), ("R", "Receipts")]
                .map { UserLabel(account: Account.migratedID, labelID: $0.0, name: $0.1) },
            viewing: .systemLabel(id: "INBOX", name: "Inbox"), canMoveToInbox: false, spam: .report)
        let host = NSHostingView(rootView: Host(all: all, query: query))
        host.layoutSubtreeIfNeeded()
        return host.fittingSize.height
    }

    /// Two points of tolerance, not half of one. The Mac mini CI runner once measured the filtered
    /// box at 255 against 254 unfiltered (2026-09-26); it never reproduced on the dev machine, alone,
    /// under saturated CPU or inside the full suite, and the cause was not found. A point of rounding
    /// is not the defect: with the hidden reserve disabled, the box measured 100 filtered and 74 with
    /// no matches against 254, so the defect is 154 points or more and 2 still catches it 77 times over.
    private let tolerance: CGFloat = 2

    func testFilteringDoesNotChangeTheBoxHeight() {
        let unfiltered = height(query: "")
        let one = height(query: "per"), none = height(query: "zzz")
        // Evidence for the next occurrence (2026-09-30). Not reproduced here in 72 isolated runs or 6
        // concurrent full suites (254/254/254 every time); the one recorded failure, CI run
        // 36251104231 on the Mac mini, had BOTH filtered boxes at 255 against 254, which reads as a
        // property of that machine rather than a race. The unverified guess is its display: a
        // headless runner session backed at 1x rounds a field holding text differently from one
        // showing its placeholder. So any difference at all says what the machine was.
        if one != unfiltered || none != unfiltered {
            let scale = NSScreen.main?.backingScaleFactor ?? 0
            print("MoveToListHeight mismatch: unfiltered=\(unfiltered) per=\(one) zzz=\(none) "
                  + "screens=\(NSScreen.screens.count) mainScale=\(scale)")
        }
        XCTAssertEqual(one, unfiltered, accuracy: tolerance,
                       "the box resized when the list was filtered to one entry")
        XCTAssertEqual(none, unfiltered, accuracy: tolerance,
                       "the box resized when nothing matched, which is the reported defect")
    }

    /// Guards the guard: the height has to come from the DESTINATIONS, or the test above would pass on
    /// a hardcoded frame that ignores how many labels the user has.
    func testTheBoxIsTallerWhenThereAreMoreDestinations() {
        let few = MoveDestinations.sections(labels: [UserLabel(account: Account.migratedID, labelID: "M", name: "Mercury")], viewing: nil,
                                            canMoveToInbox: false, spam: .report)
        let many = MoveDestinations.sections(
            labels: (0..<8).map { UserLabel(account: Account.migratedID, labelID: "L\($0)", name: "Label \($0)") }, viewing: nil,
            canMoveToInbox: false, spam: .report)
        func h(_ all: (labels: [MoveDestination], mailboxes: [MoveDestination])) -> CGFloat {
            let host = NSHostingView(rootView: Host(all: all, query: ""))
            host.layoutSubtreeIfNeeded()
            return host.fittingSize.height
        }
        XCTAssertGreaterThan(h(many), h(few))
    }
}
