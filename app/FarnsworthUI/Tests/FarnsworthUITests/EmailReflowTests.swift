import XCTest
import WebKit
@testable import FarnsworthUI

/// When a resized email is measured again (GRE-265).
final class EmailReflowTests: XCTestCase {
    func testTheFirstRealWidthIsOnlyRecorded() {
        var reflow = EmailReflow()
        // The load measures twice on its own (document end, then `didFinish`), so the first layout
        // has nothing to correct.
        XCTAssertFalse(reflow.needsMeasure(atWidth: 400))
    }

    /// The case the issue is about: the sidebar collapsing at 760 hands the content columns roughly
    /// 220 points, the text reflows shorter, and the frame keeps the taller layout as a blank band.
    func testAWiderPaneMeasuresAgain() {
        var reflow = EmailReflow()
        _ = reflow.needsMeasure(atWidth: 400)
        XCTAssertTrue(reflow.needsMeasure(atWidth: 620))
    }

    /// And the direction that actually loses content, since the overflow of a content-height web view
    /// is unreachable: `PaneScrollingWebView` hands vertical scrolling to the conversation.
    func testANarrowerPaneMeasuresAgain() {
        var reflow = EmailReflow()
        _ = reflow.needsMeasure(atWidth: 620)
        XCTAssertTrue(reflow.needsMeasure(atWidth: 400))
    }

    /// The loop-breaker, stated as a test. Measuring sets the height, SwiftUI writes it into the
    /// frame, and that frame change arrives back here. It must not ask for another measurement, or
    /// the view measures for as long as it exists.
    func testAFrameChangeAtTheSameWidthDoesNotMeasureAgain() {
        var reflow = EmailReflow()
        _ = reflow.needsMeasure(atWidth: 400)
        XCTAssertFalse(reflow.needsMeasure(atWidth: 400))
        XCTAssertFalse(reflow.needsMeasure(atWidth: 400))
    }

    func testSubPointJitterIsNotAReflow() {
        var reflow = EmailReflow()
        _ = reflow.needsMeasure(atWidth: 400)
        XCTAssertFalse(reflow.needsMeasure(atWidth: 400.4))
    }

    /// Jitter is IGNORED, not absorbed. Recording every width would let the pane drift any distance
    /// at all in half-point steps without ever being measured again.
    func testJitterAccumulatesUntilItIsARealChange() {
        var reflow = EmailReflow()
        _ = reflow.needsMeasure(atWidth: 400)
        XCTAssertFalse(reflow.needsMeasure(atWidth: 400.4))
        XCTAssertFalse(reflow.needsMeasure(atWidth: 400.8))
        XCTAssertTrue(reflow.needsMeasure(atWidth: 401.2), "half a point at a time moved a whole point")
    }

    /// A view that has not been laid out yet reports a collapsed body rather than the email, and it
    /// must not become the baseline either: doing so would make the first real layout look like a
    /// several-hundred-point reflow.
    func testAViewWithNoWidthYetIsNeitherMeasuredNorRecorded() {
        var reflow = EmailReflow()
        XCTAssertFalse(reflow.needsMeasure(atWidth: 0))
        XCTAssertFalse(reflow.needsMeasure(atWidth: 400))
    }
}

/// The mechanism behind it, which is the part most likely to be silently wrong (GRE-265).
@MainActor
final class PaneScrollingWebViewResizeTests: XCTestCase {
    /// `setFrameSize` rather than `layout()`. SwiftUI assigns a representable's frame directly, and
    /// an NSView handed a frame is not guaranteed to be asked to lay out, so a `layout()` override
    /// would compile, look right, and never fire. This fails if that choice is reverted.
    func testChangingTheFrameReportsTheNewWidth() {
        let web = PaneScrollingWebView(frame: NSRect(x: 0, y: 0, width: 300, height: 100),
                                       configuration: WKWebViewConfiguration())
        var reported: [CGFloat] = []
        web.onResize = { reported.append($0.bounds.width) }

        web.frame = NSRect(x: 0, y: 0, width: 620, height: 100)

        XCTAssertEqual(reported, [620])
    }

    /// The web view holds the closure, so the closure must not hold the coordinator back. Nothing
    /// here can prove the absence of a cycle; what it can prove is that the view does not retain a
    /// callback owner of its own, which is the shape the wiring depends on.
    func testTheCallbackIsClearedWithoutTouchingTheView() {
        let web = PaneScrollingWebView(frame: .zero, configuration: WKWebViewConfiguration())
        web.onResize = { _ in XCTFail("a cleared callback still fired") }
        web.onResize = nil
        web.frame = NSRect(x: 0, y: 0, width: 400, height: 100)
    }
}
