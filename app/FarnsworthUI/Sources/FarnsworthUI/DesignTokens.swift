import SwiftUI
import CoreGraphics

/// sRGB color stored as components so palette values stay testable without
/// comparing opaque SwiftUI `Color`s. `.color` is the SwiftUI bridge.
public struct DSColor: Equatable, Sendable {
    public let r, g, b, a: Double   // each 0...1

    public var color: Color { Color(.sRGB, red: r, green: g, blue: b, opacity: a) }

    public static func hex(_ s: String) -> DSColor {
        var h = s
        if h.hasPrefix("#") { h.removeFirst() }
        let v = UInt64(h, radix: 16) ?? 0
        return DSColor(r: Double((v >> 16) & 0xFF) / 255,
                       g: Double((v >> 8) & 0xFF) / 255,
                       b: Double(v & 0xFF) / 255, a: 1)
    }
    public static func rgba(_ r: Int, _ g: Int, _ b: Int, _ a: Double) -> DSColor {
        DSColor(r: Double(r) / 255, g: Double(g) / 255, b: Double(b) / 255, a: a)
    }
}

/// A full theme's worth of semantic roles plus the Farnsworth accent ramp.
/// Mirrors the kit's attribute matrix: dark is a discrete override, not a media query.
public struct Palette: Sendable {
    public let bg, surface, surfaceRaised, text, textMuted, border, hover: DSColor
    public let accent, accentPress, accentTint, onAccent, danger, success: DSColor
    // Text drawn ON the macOS system selection highlight (a saturated blue in BOTH themes), NOT on the
    // Farnsworth accent surface. White in both themes, matching AppKit's alternateSelectedControlTextColor.
    // Distinct from `onAccent`, whose dark-mode value (#121317) is near-black and unreadable on selection.
    public let onSelection: DSColor
    /// The window's chrome band: the strip behind the unified toolbar, over the CONTENT columns.
    ///
    /// NOT across the full window. The band stops at the sidebar's trailing edge, because macOS 27
    /// already paints the strip above the sidebar in the sidebar's own material and running over it
    /// made things worse rather than better. `SplitToolbarBand` in `WindowChrome.swift` is the
    /// canonical record of that measurement, including why the band does not read back as the values
    /// below on screen and cannot be made to.
    ///
    /// This was `sidebar`, the one surface that differed from the window's ground, because macOS 26
    /// floated the sidebar as an inset glass panel and the alleyway around it was unreachable, so the
    /// alleyway had to become the reference. macOS 27 removes the panel and runs sidebars to the
    /// window's edges, so the sidebar is now the SYSTEM material and paints itself.
    ///
    /// LIGHT AND DARK ARE DERIVED DIFFERENTLY, and confusing them is how this gets broken.
    ///
    /// Neither value is what the band renders as; the system composites a lightening layer over the
    /// titlebar strip (see `SplitToolbarBand`). Light happens to survive that almost untouched, so
    /// #F5F5F5 is the measured system sidebar colour and renders as #F7F7F7, two steps off the
    /// sidebar beside it. Dark does not survive it: the same approach shipped #323232, which rendered
    /// as #414141, a 15 step from the sidebar and 25 from the message list against Apple Mail's
    /// reference of 1 and 11.
    ///
    /// So the DARK value is a PRE-COMPOSITE INPUT, chosen by measurement so the rendered result lands
    /// where it should, and it is deliberately NOT the colour the dark sidebar renders as. #232323
    /// renders as #2F2F2F, which is byte-identical to Apple Mail's own toolbar, against a #323232
    /// sidebar and a #282828 list: steps of about 3 and 7.
    ///
    /// "About" because the system sidebar material is not perfectly constant: it measured #323232 in
    /// a 900pt window and #313131 in a 1279pt one, on the same machine and the same wallpaper. We do
    /// not paint that surface so we cannot pin it, which is the other reason the band is judged by
    /// the STEP between surfaces rather than by matching an exact sidebar value.
    ///
    /// Do not "correct" the dark value back to the sidebar's measured #323232. That is the version
    /// that was measured and rejected. Apple Mail groups the same way it does here, toolbar #2F2F2F
    /// against sidebar #303030.
    ///
    /// Opaque on purpose, not a material. See `SplitToolbarBand` for that measurement too.
    ///
    /// Whether this VALUE is still the right one is an OPEN FOUNDER QUESTION rather than a settled
    /// choice. It was picked so a full-width band would match the sidebar; the band is now inset and
    /// has no sidebar to match, and in dark it composites to #414141 over a #282828 list, a step of
    /// 25 where Apple Mail's own toolbar-to-list step is 11. Reverting the fill to
    /// `windowBackgroundColor` is a one-line change and is the founder's call, not a reviewer's.
    public let chrome: DSColor

    public static let light = Palette(
        bg: .hex("#F4F2EC"), surface: .hex("#FFFFFF"), surfaceRaised: .hex("#FFFFFF"),
        text: .hex("#121317"), textMuted: .hex("#6E6C66"), border: .hex("#DCD9CF"),
        hover: .rgba(18, 19, 23, 0.05),
        accent: .hex("#3B3BD9"), accentPress: .hex("#3030B2"), accentTint: .rgba(59, 59, 217, 0.14),
        onAccent: .hex("#FFFFFF"), danger: .hex("#C8462F"), success: .hex("#2E7D46"),
        onSelection: .hex("#FFFFFF"),
        // The measured light system sidebar colour. Renders as #F7F7F7 after the titlebar composite,
        // two steps off the sidebar, so light needs no correction. See the token's doc comment.
        chrome: .hex("#F5F5F5"))

    public static let dark = Palette(
        bg: .hex("#121317"), surface: .hex("#1C1D23"), surfaceRaised: .hex("#24252C"),
        text: .hex("#F4F2EC"), textMuted: .hex("#8A8891"), border: .rgba(255, 255, 255, 0.14),
        hover: .rgba(255, 255, 255, 0.06),
        accent: .hex("#8285F2"), accentPress: .hex("#6E71E8"), accentTint: .rgba(130, 133, 242, 0.16),
        onAccent: .hex("#121317"), danger: .hex("#C8462F"), success: .hex("#2E7D46"),
        onSelection: .hex("#FFFFFF"),
        // A PRE-COMPOSITE INPUT, not the sidebar's colour. Renders as #2F2F2F, matching Apple Mail's
        // toolbar exactly. The sidebar's own #323232 was tried here and rendered #414141. See the
        // token's doc comment before changing this.
        chrome: .hex("#232323"))
}

public enum Space {
    public static let s1: CGFloat = 4
    public static let s2: CGFloat = 8
    public static let s3: CGFloat = 12
    public static let s4: CGFloat = 16
    public static let s5: CGFloat = 24
    public static let s6: CGFloat = 32
    public static let s8: CGFloat = 48
    public static let s10: CGFloat = 64
}

public enum FontSize {
    public static let xs: CGFloat = 12
    public static let sm: CGFloat = 14
    public static let base: CGFloat = 16
    public static let lg: CGFloat = 20
    public static let xl: CGFloat = 28
    public static let xxl: CGFloat = 40
    public static let xxxl: CGFloat = 56
    public static let display: CGFloat = 80
}

public enum Radius {
    public static let sm: CGFloat = 8
    public static let md: CGFloat = 10
    public static let lg: CGFloat = 16
    public static let pill: CGFloat = 999
}

public enum DSFont {
    /// The kit's `--ds-font-sans` is GT America. The desktop face is not installed in this
    /// slice, so we resolve to the system face. The fallback is explicit and named here rather
    /// than left to `Font.custom`, which substitutes SILENTLY when a face is missing (Core Text
    /// substitutes rather than throwing). When the desktop faces land (GRE-212), swap to
    /// `Font.custom("GT America", size: size).weight(weight)` keeping this system path as fallback.
    public static func sans(_ size: CGFloat, weight: Font.Weight = .regular) -> Font {
        .system(size: size, weight: weight)
    }
}
