import XCTest
@testable import FarnsworthUI

/// The message list and the sidebar must inset their row treatments by the same amount, because they
/// sit side by side and a mismatch reads as a misalignment straight down the window.
///
/// This exists because the two drifted: the sidebar's drop-target highlight used 8 while the native
/// sidebar selection it was written to match is inset 10 (measured on the running app), and the
/// message list's selection was not inset at all. Pinning the constant alone would be circular, so
/// the assertion that matters is that there is exactly ONE constant and both surfaces resolve to it.
final class SelectionGeometryTests: XCTestCase {
    func testTheSelectionInsetMatchesTheNativeSidebarPill() {
        // Measured on the running app at a 900pt window: the sidebar column spans x=0..219 and the
        // native selected pill runs x=11..209. Apple Mail measures the same 10pt in its own window.
        XCTAssertEqual(MailboxColumns.selectionInset, 10)
    }

    func testTheCornerRadiusIsTheOneTheCodebaseAlreadyUses() {
        // Mail's corner resolves at about 7pt with roughly a point of antialiasing uncertainty. 8 is
        // inside that error and is what the drop-target highlight already used, so keeping it avoids
        // changing a second thing for no visible gain.
        XCTAssertEqual(MailboxColumns.selectionCornerRadius, 8)
    }

    func testBothRowTreatmentsAreDrawnFromTheSameConstant() {
        // The real invariant. A second hard-coded copy anywhere is what lets them drift, so this
        // fails if someone reintroduces a literal instead of reading the shared value.
        let sources = [
            "app/FarnsworthUI/Sources/FarnsworthUI/Views/MailListView.swift",
            "app/FarnsworthUI/Sources/FarnsworthUI/Views/SidebarView.swift",
        ]
        for relative in sources {
            let url = URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent()   // FarnsworthUITests
                .deletingLastPathComponent()   // Tests
                .deletingLastPathComponent()   // FarnsworthUI
                .appendingPathComponent(relative.replacingOccurrences(of: "app/FarnsworthUI/", with: ""))
            let text = try! String(contentsOf: url, encoding: .utf8)
            XCTAssertTrue(text.contains("MailboxColumns.selectionInset"),
                          "\(relative) must read the shared inset, not a literal")
            XCTAssertTrue(text.contains("MailboxColumns.selectionCornerRadius"),
                          "\(relative) must read the shared radius, not a literal")
        }
    }
}
