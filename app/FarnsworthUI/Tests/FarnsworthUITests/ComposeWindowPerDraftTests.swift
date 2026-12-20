import XCTest
import SwiftUI
@testable import FarnsworthUI

/// Opening a draft that already has a compose window brings that window forward instead of opening a
/// second one (founder, 2026-11-04). Two windows on one draft write over each other's saves.
@MainActor
final class ComposeWindowPerDraftTests: XCTestCase {
    private var presenter: ComposeWindowPresenter!
    override func setUp() { presenter = ComposeWindowPresenter() }
    override func tearDown() { presenter.closeAllForTesting() }

    func testTheSameDraftOpensOnce() {
        XCTAssertTrue(presenter.present(title: "A", draft: "acct/draft-1") { _, _ in Text("a") })
        XCTAssertFalse(presenter.present(title: "A", draft: "acct/draft-1") { _, _ in Text("a") })
        XCTAssertEqual(presenter.openCount, 1)
    }

    func testAnotherDraftOrANewMessageOpensItsOwn() {
        presenter.present(title: "A", draft: "acct/draft-1") { _, _ in Text("a") }
        presenter.present(title: "B", draft: "acct/draft-2") { _, _ in Text("b") }
        presenter.present(title: "New", draft: nil) { _, _ in Text("c") }
        presenter.present(title: "New", draft: nil) { _, _ in Text("d") }
        XCTAssertEqual(presenter.openCount, 4)
    }

    /// A new message becomes a draft at its first save; from then on, opening that draft finds it.
    func testAWindowNamesItsDraftOnceItHasOne() {
        var name: ((String?) -> Void)?
        presenter.present(title: "New", draft: nil) { _, register in name = register; return Text("a") }
        name?("acct/draft-9")
        XCTAssertFalse(presenter.present(title: "A", draft: "acct/draft-9") { _, _ in Text("a") })
        XCTAssertEqual(presenter.openCount, 1)
    }

    func testAClosedWindowNoLongerHoldsItsDraft() {
        presenter.present(title: "A", draft: "acct/draft-1") { _, _ in Text("a") }
        presenter.closeAllForTesting()
        XCTAssertTrue(presenter.present(title: "A", draft: "acct/draft-1") { _, _ in Text("a") })
    }
}
