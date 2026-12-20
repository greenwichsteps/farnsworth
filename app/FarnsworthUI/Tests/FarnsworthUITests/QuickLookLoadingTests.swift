import XCTest
@testable import FarnsworthUI

/// GRE-576 follow-up: Quick Look on an attachment that is not downloaded yet took ~8 s with no sign
/// anything was happening. The chip now says "Loading preview…" while the fetch runs, and stops when
/// the panel opens or the fetch fails.
@MainActor
final class QuickLookLoadingTests: XCTestCase {
    func testLoadingIsOnWhileTheFetchRunsAndOffWhenThePanelOpens() async {
        var states: [Bool] = []
        var duringWork: Bool?
        var loading = false
        let shown = await PreviewLoading.run(setLoading: { loading = $0; states.append($0) }) {
            duringWork = loading
            return true
        }
        XCTAssertTrue(shown)
        XCTAssertEqual(duringWork, true, "nothing said a preview was loading while it loaded")
        XCTAssertEqual(states, [true, false])
        XCTAssertFalse(loading)
    }

    func testLoadingGoesOffWhenTheFetchFails() async {
        var loading = false
        let shown = await PreviewLoading.run(setLoading: { loading = $0 }) { false }
        XCTAssertFalse(shown)
        XCTAssertFalse(loading, "a failed fetch left the chip saying it was loading")
    }

    func testTheChipSaysLoadingInPlaceOfItsSize() {
        XCTAssertEqual(PreviewLoading.detail(size: "2 MB", loading: true), "Loading preview…")
        XCTAssertEqual(PreviewLoading.detail(size: nil, loading: true), "Loading preview…")
        XCTAssertEqual(PreviewLoading.detail(size: "2 MB", loading: false), "2 MB")
        XCTAssertNil(PreviewLoading.detail(size: nil, loading: false))
    }
}
