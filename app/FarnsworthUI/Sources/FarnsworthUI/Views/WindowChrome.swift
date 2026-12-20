import SwiftUI
import AppKit

/// Reaches the hosting `NSWindow` to set the one piece of titlebar chrome SwiftUI does not expose.
///
/// The problem it solves: the toolbar needed to read as its own band, separated from the content, WITHOUT
/// covering the sidebar.
///
/// `toolbarBackground` is not the answer, for two different reasons in two different OS versions. On
/// macOS 26 it painted the entire titlebar whichever view declared it, so the sidebar lost its top.
/// On macOS 27 it is simply a no-op against a `NavigationSplitView`: measured 2026-09-15, the window
/// is byte-identical with and without `.toolbarBackground(.visible, for: .windowToolbar)`.
///
/// Scoping it to the content columns does not help, and reclaiming the strip with `ignoresSafeArea`
/// on the sidebar drags the sidebar's CONTENT up under the toolbar where it gets clipped.
///
/// AppKit already has the right primitive. `titlebarSeparatorStyle = .line` draws the separator across
/// the titlebar, and because a `NavigationSplitView` installs a tracking separator for its sidebar, the
/// line is drawn only across the NON-sidebar region — which is precisely what Mail and another Mac mail app show.
/// The sidebar keeps its full-height material and sits above the line.
struct WindowChrome: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        let probe = NSView()
        // The view has no window until it is in the hierarchy, so this has to wait a turn.
        DispatchQueue.main.async { Self.apply(to: probe.window) }
        return probe
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        DispatchQueue.main.async { Self.apply(to: nsView.window) }
    }

    /// Every write is guarded on the value actually differing.
    ///
    /// `updateNSView` runs on EVERY SwiftUI update of `RootView`. These guards were added when
    /// `RootView` also re-evaluated on a `sidebarTrailing` value that a `GeometryReader` updated
    /// CONTINUOUSLY during a window or divider drag, which enqueued one main-queue block per frame.
    /// That tracker is STILL HERE, so the per-frame case is still live: GRE-470 tried a full-width
    /// band, which would have needed no such measurement, but the measurement sent it back to an
    /// inset band and the inset has to come from somewhere. The guards therefore carry their original
    /// weight, not merely a residual one: ordinary SwiftUI updates still reach here,
    /// and neither `toolbarStyle` (which drives a titlebar relayout) nor `backgroundColor` (which
    /// invalidates the window background) is documented to no-op on an equal value.
    private static func apply(to window: NSWindow?) {
        guard let window else { return }
        // `.unified` is what Mail uses; SwiftUI leaves this `.automatic` (probed on the live window),
        // which is why the titlebar never took on a band of its own.
        if window.toolbarStyle != .unified { window.toolbarStyle = .unified }
        // Keep the window's NAME but not its titlebar text. The Window menu and the Dock read
        // `title`, and `navigationTitle("")` used to get the second by destroying the first, leaving a
        // blank Window menu entry. The unified toolbar already renders the mailbox name in its own
        // title slot, so the titlebar text is pure duplication.
        //
        // This line is NOT sufficient on its own, and that is the whole reason
        // `RootView.hidingWindowTitle()` exists. `.hidden` was honoured through macOS 26; macOS 27
        // draws the title ANYWAY, which is the doubled title the founder reported (GRE-470).
        // `toolbar(removing: .title)` inside that wrapper is what actually removes it. Do not delete
        // the wrapper as redundant with this line: this line is what keeps the window NAMED, and 27
        // ignores its hiding half.
        if window.titleVisibility != .hidden { window.titleVisibility = .hidden }
        if window.titlebarSeparatorStyle != .line { window.titlebarSeparatorStyle = .line }
        // The SYSTEM window background: the same colour the message list and the reading pane fill
        // with, so the two content columns and anything showing between them read as one ground. It
        // shows wherever a pane has not painted, most visibly the strip newly exposed during a live
        // resize. It was `palette.bg`, which left the reading pane cream once everything else moved
        // to the system colour.
        //
        // The TOOLBAR is no longer this colour. GRE-470 moved the band onto `palette.chrome`, so the
        // titlebar strip over the content columns is deliberately a step off this ground. The macOS 26
        // alleyway this used to match is gone too, with the floating sidebar panel it surrounded, and
        // the sidebar now paints itself in the system material.
        if window.backgroundColor != .windowBackgroundColor {
            window.backgroundColor = .windowBackgroundColor
        }
    }
}

extension View {
    /// A hairline under the toolbar, across this column.
    ///
    /// The band itself is NOT drawn here — see `SplitToolbarBand`. A per-column fill cannot cover the
    /// split view's vertical divider, which is drawn above it and ran up through the toolbar as a seam.
    ///
    /// No horizontal padding. It used to extend a point past each edge to stay continuous across that
    /// divider, from when the band was drawn per column; `SplitToolbarBand` covers the divider now.
    ///
    /// The review predicted the two columns' overlapping 2pt would double-composite into a dark nick
    /// at the boundary. It does NOT: measured across the divider before and after removing the padding,
    /// the row is byte-identical and uniform (#DEDDDC, with the single #DFDFDF column being the divider
    /// itself). The padding is removed because it is provably doing nothing, not because it was
    /// causing that.
    func toolbarBand(_ palette: Palette) -> some View {
        overlay(alignment: .top) {
            Rectangle()
                .fill(palette.textMuted.color.opacity(0.18))
                .frame(height: 1)
                .allowsHitTesting(false)
        }
    }
}

/// Paints the toolbar band ABOVE the split view, starting at the sidebar's trailing edge.
///
/// Verified 2026-09-11 with a colour probe and a pixel dump: the split view's own vertical divider is
/// drawn ABOVE any per-column overlay. Pixels ON the divider stayed (0,0,0) through a full-height red
/// band while the pixel beside it read red, so a per-column band can never cover the seam that runs up
/// through the toolbar. An overlay on the split view AS A WHOLE is composited above it, which is why
/// the band lives here. That is still the band's job and is why it cannot be deleted: without it the
/// divider shows in the toolbar and the two content columns expose their own grounds behind it
/// (measured #282828 list, #242424 detail).
///
/// GRE-470 tried running it across the FULL window width, so the toolbar would group with the sidebar
/// the way Apple Mail does (toolbar #2F2F2F, sidebar #303030, list #242424). Measured on macOS 27 that
/// is both unnecessary and unachievable, and the band was put back on the inset.
///
/// Unnecessary, because the system already extends the sidebar to the window's edges. With the band
/// inset, a scan down x=100 on a 900x492 window in dark mode reads #323232 from y=0 through y=70 with
/// no step where the toolbar line falls at y=52. That continuous surface IS the grouped look.
///
/// Unachievable, because the system composites a lightening layer over anything painted in the
/// titlebar strip. The same `chrome` token that resolves to #323232 below the line came back #414141
/// above it, a 15-per-channel seam across the whole width of the sidebar column. A flat token cannot
/// track that, since the compositing applies to whatever the token resolves to, and the transform is
/// not a plain alpha blend: filling the band pure (255,0,0) read back #F14B2D, which also proves the
/// band is drawn and then ALTERED rather than covered.
///
/// The inset must be MEASURED, not guessed, which is why `RootView` tracks the sidebar's trailing
/// edge: a hardcoded 228 against a real edge of 220 left 8pt of the message list's own ground
/// (#282828) showing in the strip. That same scan found flat list ground at x=220..227 with no
/// shadow falloff, which independently confirms macOS 26's 24pt `panelShadowReach` has nothing left
/// to clear and is why it was deleted rather than reduced.
///
/// All of those readings are DARK MODE on an ACTIVE window. Light mode HAS since been measured, on
/// 2026-09-16 and again on 2026-09-18, and it behaves differently in degree rather than in kind: the
/// composite lightens there too, but so little that the light token needs no correction. Light reads
/// band #F7F7F7 against a #FFFFFF list, where dark needs a pre-compensated token to land in the same
/// relationship. `Palette.chrome` carries that asymmetry and is the place to read about it.
///
/// The inset holds in both themes regardless, because it keeps the band off the sidebar instead of
/// trying to match it.
///
/// THIS COMMENT IS THE CANONICAL RECORD of that measurement. `MailboxColumns.bandInset`,
/// `RootView` and `Palette.chrome` point here rather than repeating it.
///
/// The fill is a flat opaque colour rather than a material, deliberately. An NSVisualEffectView using
/// `.sidebar` with `.behindWindow` blending measured #545454 with the window active, far lighter than
/// the #323232 it needs to match, because `.behindWindow` samples the desktop. That is exactly the
/// wallpaper dependence GRE-432 went opaque to escape.
///
/// The height is MEASURED, not assumed. `ignoresSafeArea` repositions the band to the window top but
/// does NOT grow it: an earlier `frame(height: 1)` drew a one-point line at the very top of the
/// window and the band look was coming from `toolbarStyle = .unified` alone.
struct SplitToolbarBand: ViewModifier {
    let palette: Palette
    let leadingInset: CGFloat
    @State private var strip: CGFloat = 0

    func body(content: Content) -> some View {
        content
            .background {
                GeometryReader { geo in
                    Color.clear.onChange(of: geo.safeAreaInsets.top, initial: true) { _, h in
                        strip = h
                    }
                }
            }
            .overlay(alignment: .topLeading) {
                palette.chrome.color
                    .frame(height: max(strip, 1))
                    .padding(.leading, max(leadingInset, 0))
                    .ignoresSafeArea(.container, edges: .top)
                    .allowsHitTesting(false)
            }
    }
}
