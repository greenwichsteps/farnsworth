import Foundation
import CoreGraphics

/// A wide email's sideways scroll bar, pinned to the bottom of the pane (founder, 2026-11-09, as another Mac mail app does).
///
/// The email view is as tall as its content, so WebKit's own horizontal bar sits at the email's very bottom:
/// to reach it the founder scrolled to the end of the message, dragged, and scrolled back up to read what
/// it uncovered (a 600px-wide Bilt notice in a narrow window). While a wide email runs past the bottom of
/// the pane, the view draws a second bar at the bottom of its VISIBLE part (`PaneScrollingWebView`), and
/// it steps aside once the email's own bar is in view. Trackpad sideways swipes and Shift-wheel already
/// scrolled it from anywhere (`EmailScrollRouting`); this is for everyone else.
///
/// The page reports where it is scrolled to over `messageName`, from the isolated world (page JavaScript
/// stays off). Numbers only: nothing of the email's text leaves the page.
enum EmailHorizontalScroll {
    static let messageName = "hscroll"

    /// `[scrollLeft, scrollWidth, clientWidth]` of the scrolling element, read through Document's own
    /// getter (a sender's `<img name="scrollingElement">` shadows the plain read).
    static let read = "((e) => [e.scrollLeft, e.scrollWidth, e.clientWidth])"
        + "(Object.getOwnPropertyDescriptor(Document.prototype, 'scrollingElement').get.call(document))"

    /// Posts `read` whenever the page scrolls or its viewport changes size. Installed after the height
    /// script. A scroll event fires at most once a frame, so no throttle. Images loading later change the
    /// width without a scroll; `EmailWebView` reads it again whenever it measures the height.
    static let script = """
    (() => {
      const post = () => window.webkit.messageHandlers.\(messageName).postMessage(\(read));
      window.addEventListener('scroll', post, { passive: true });
      window.addEventListener('resize', post);
      post();
    })();
    """

    /// Scrolls the page sideways to `left` (WebKit clamps it to the page).
    static func scrollTo(_ left: Double) -> String {
        "Object.getOwnPropertyDescriptor(Document.prototype, 'scrollingElement').get.call(document).scrollLeft = \(left.isFinite ? left : 0)"
    }

    /// Where the page is scrolled to, as it last reported.
    struct Position: Equatable {
        var left: Double = 0
        var width: Double = 0
        var client: Double = 0

        /// From the page's `[scrollLeft, scrollWidth, clientWidth]`; nil for anything else.
        init?(message: Any) {
            guard let a = message as? [NSNumber], a.count == 3 else { return nil }
            left = a[0].doubleValue; width = a[1].doubleValue; client = a[2].doubleValue
        }
        init(left: Double = 0, width: Double = 0, client: Double = 0) {
            self.left = left; self.width = width; self.client = client
        }

        /// How far the page can scroll sideways. Under a point is rounding, not overflow.
        var range: Double { width - client >= 1 ? width - client : 0 }
        var overflows: Bool { range > 0 && client > 0 }
        /// The scroller's knob: where it sits (0...1) and how much of the track it fills.
        var knobValue: Double { overflows ? min(max(left / range, 0), 1) : 0 }
        var knobProportion: Double { overflows ? client / width : 1 }

        /// Where a scroller interaction takes the page: the knob dragged to `value`, or a page left or right.
        func left(forKnob value: Double) -> Double { min(max(value, 0), 1) * range }
        func left(paging forward: Bool) -> Double {
            let page = max(client - 40, client * 0.5)   // keep a sliver of what was on screen, as a page key does
            return min(max(left + (forward ? page : -page), 0), range)
        }
    }

    /// The pinned bar's frame in the web view's (flipped) bounds, or nil when it should not show.
    ///
    /// It shows while the email overflows sideways, the email's own bar (its bottom `thickness` points)
    /// is NOT in view, and enough of the email is in view to hold a bar over content (three bars' worth).
    /// It spans the view's width and sits on the bottom edge of `visible`, the part the pane shows.
    static func pinnedFrame(bounds: CGRect, visible: CGRect, thickness: CGFloat, overflows: Bool) -> CGRect? {
        guard overflows, thickness > 0, !visible.isEmpty, visible.height >= thickness * 3 else { return nil }
        guard visible.maxY < bounds.maxY - 0.5 else { return nil }   // the email's own bar is showing
        return CGRect(x: bounds.minX, y: visible.maxY - thickness, width: bounds.width, height: thickness)
    }
}
