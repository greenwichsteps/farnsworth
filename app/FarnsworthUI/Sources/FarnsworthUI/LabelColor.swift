import Foundation

/// What colour to actually DRAW for a Gmail label (GRE-407).
///
/// Gmail has stored a colour per user label since GRE-217 (`Label.bgColor`, e.g. Mercury's `#8e63ce`)
/// and nothing has ever drawn one. The reason this is not simply "use the hex" is that **Gmail picks
/// those colours against Gmail's own white UI**, and this app has a dark mode. Its palette includes
/// near-black entries, which are perfectly legible in Gmail's label chips and invisible against our
/// `#323232` sidebar. A swatch nobody can see is worse than no swatch: it reads as a rendering bug.
///
/// So the rule is not "show the colour", it is "show a colour that is VISIBLE, as close to Gmail's as
/// that allows". The ratio is computed from the two colours rather than pinned to a table of hexes,
/// which is what GRE-237 settled for the marketing site: a compliant recolour should pass and a
/// regression should fail naming the number.
///
/// How narrow the safe band is, measured rather than assumed: solving for the greys that clear 3:1
/// against BOTH of our sidebar grounds (#F5F5F5 and #323232) gives exactly #7b7b7b through #8e8e8e,
/// twenty values out of 256. #6a6a6a reads as a perfectly safe mid-grey and is 2.37:1 on the dark
/// sidebar. Two tests here were first written assuming a mid-grey needed no help; both were wrong,
/// and the assertion that walks Gmail's whole published palette on both themes is the one that would
/// have caught shipping the raw hex.
public enum LabelColor {
    /// The floor a swatch must clear against the surface behind it.
    ///
    /// 3:1, the WCAG AA threshold for non-text graphics, not the 4.5:1 for body text. These are dots
    /// and chip strokes and never carry the label's NAME, which is drawn in `palette.text` beside
    /// them; holding a decorative mark to a text ratio would flatten every colour Gmail offers toward
    /// the same two extremes and lose the only thing the swatch is for.
    public static let minimumRatio: Double = 3

    /// What a sidebar swatch actually sits on.
    ///
    /// The macOS 27 sidebar is a SYSTEM material, not one of our palette tokens, so there is nothing
    /// to read it from: these are the values GRE-470 measured on this machine. If the material ever
    /// changes under us the swatches stay legible or not by luck, which is why the pair is named here
    /// rather than inlined at the one call site.
    public static func sidebarGround(dark: Bool) -> DSColor {
        dark ? DSColor.hex("#323232") : DSColor.hex("#F5F5F5")
    }

    /// What a message-list chip sits on: the list column's own ground, measured by GRE-470.
    public static func listGround(dark: Bool) -> DSColor {
        dark ? DSColor.hex("#282828") : DSColor.hex("#FFFFFF")
    }

    /// WCAG relative luminance (sRGB, with the piecewise gamma expansion).
    public static func luminance(_ c: DSColor) -> Double {
        func channel(_ v: Double) -> Double {
            v <= 0.03928 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * channel(c.r) + 0.7152 * channel(c.g) + 0.0722 * channel(c.b)
    }

    /// WCAG contrast ratio, 1 (identical) to 21 (black on white).
    public static func contrast(_ a: DSColor, _ b: DSColor) -> Double {
        let (l1, l2) = (luminance(a), luminance(b))
        return (max(l1, l2) + 0.05) / (min(l1, l2) + 0.05)
    }

    /// Gmail's hex, parsed STRICTLY, or nil.
    ///
    /// Deliberately not `DSColor.hex`, which is for our own literals: it returns BLACK for anything it
    /// cannot parse, because a typo in a token we wrote is a bug we would see on screen. A label
    /// colour is input from a server, and silently turning junk into black would put an invisible
    /// swatch on a dark sidebar with nothing to say why. Nil means "no colour", and the view then
    /// draws no swatch at all, which is honest.
    public static func parse(_ hex: String?) -> DSColor? {
        guard var h = hex else { return nil }
        if h.hasPrefix("#") { h.removeFirst() }
        guard h.count == 6, h.allSatisfy(\.isHexDigit), let v = UInt64(h, radix: 16) else { return nil }
        return DSColor(r: Double((v >> 16) & 0xFF) / 255,
                       g: Double((v >> 8) & 0xFF) / 255,
                       b: Double(v & 0xFF) / 255, a: 1)
    }

    /// The colour to draw for this label on this ground, or nil when there is none to draw.
    ///
    /// Gmail's colour when it is already visible, which is the common case. Otherwise it is blended
    /// toward whichever extreme the ground is further from — lightened on a dark ground, darkened on a
    /// light one — in small steps, so the HUE survives as far as it can. Blending rather than
    /// substituting is the point: a user who coloured a label purple should still see purple, just a
    /// purple they can find.
    public static func swatch(for hex: String?, on ground: DSColor) -> DSColor? {
        guard let colour = parse(hex) else { return nil }
        return visible(colour, on: ground)
    }

    /// The same, for a colour already parsed. `DSColor` does not carry its hex, so a caller holding
    /// one cannot go back through `swatch(for:on:)`.
    public static func visible(_ colour: DSColor, on ground: DSColor) -> DSColor {
        guard contrast(colour, ground) < minimumRatio else { return colour }
        // Toward white on a dark ground, toward black on a light one. Decided by the GROUND's own
        // luminance and not the label's: a mid-grey label on a mid-grey ground has to move, and only
        // the ground can say which way has room.
        let target: DSColor = luminance(ground) < 0.5
            ? DSColor(r: 1, g: 1, b: 1, a: colour.a)
            : DSColor(r: 0, g: 0, b: 0, a: colour.a)
        var best = colour
        // Twenty steps of 5%. A loop rather than a solve because contrast is not linear in the blend,
        // and twenty comparisons on a colour we redraw at most once per label is not worth a solver.
        for step in 1...20 {
            let t = Double(step) / 20
            let blended = mix(colour, target, t)
            best = blended
            if contrast(blended, ground) >= minimumRatio { return blended }
        }
        // Even the extreme did not clear it, which needs a ground that is itself mid-grey. Return the
        // furthest we got rather than the original: something visible-ish beats nothing.
        return best
    }

    /// Which of black or white to write ON a chip filled with this colour.
    ///
    /// Gmail's `bgColor` is a BACKGROUND colour: it stores a `textColor` beside it and draws the pair
    /// as a filled chip. That is why the warm end of its palette is so bright — `#fad165` is a
    /// perfectly good background and a poor foreground. Used as a chip fill, a colour needs no lifting
    /// at all, because the thing that has to be legible is the text on top of it.
    ///
    /// Computed rather than read from `Label.textColor` so a label whose colour was set outside
    /// Gmail's picker, or synced before GRE-217 enriched it, still gets a readable chip.
    public static func onChip(_ fill: DSColor) -> DSColor {
        let black = DSColor(r: 0, g: 0, b: 0, a: 1), white = DSColor(r: 1, g: 1, b: 1, a: 1)
        return contrast(black, fill) >= contrast(white, fill) ? black : white
    }

    /// A label chip: a pale tint of the label's colour, with ink of the SAME HUE on top (founder
    /// decision, 2026-09-23, chosen from a rendered comparison of four treatments).
    ///
    /// This is Gmail's own look, and it replaced filling the chip with the raw colour and writing
    /// black or white on it. That treatment measured fine on average and failed where it mattered:
    /// `onChip` picks whichever of black and white measures HIGHER, which is a tie-break, and a
    /// tie-break always returns something even when both options are poor. Mercury (`#8e63ce`) is
    /// black 4.83 against white 4.35 — the narrowest gap and the LOWEST winning ratio in Gmail's whole
    /// palette — so the one chip the founder happened to own was the one the rule served worst.
    ///
    /// Two treatments were rejected by rendering them. Darkening the fill until white fits turns
    /// Orange brown, Yellow olive and Pink maroon: the contrast is bought with the identity, which is
    /// the only thing a label colour is for. White on the raw fill is handsome on the dark half of the
    /// palette and illegible on the light half (Yellow 1.46:1).
    ///
    /// Both parts are computed against the GROUND, so the same rule serves both themes: the fill
    /// blends toward the surface until the chip is a tint of it rather than a block on it, and the ink
    /// moves the other way until it is comfortably readable on that tint. On a dark list this is a
    /// deep tint with light ink, which is what Gmail's own dark mode does.
    public static func chip(_ colour: DSColor, on ground: DSColor) -> (fill: DSColor, text: DSColor) {
        var fill = colour
        for step in 1...20 {
            fill = mix(colour, ground, Double(step) / 20)
            if contrast(fill, ground) <= tintRatio { break }
        }
        // Away from the ground, which is the direction that has room: darker on a light surface,
        // lighter on a dark one. The hue is carried by the blend, so the ink stays recognisably the
        // label's colour rather than collapsing to black or white.
        let away: DSColor = luminance(ground) < 0.5
            ? DSColor(r: 1, g: 1, b: 1, a: 1)
            : DSColor(r: 0, g: 0, b: 0, a: 1)
        var ink = colour
        for step in 0...20 {
            ink = mix(colour, away, Double(step) / 20)
            if contrast(ink, fill) >= textRatio { break }
        }
        return (fill, ink)
    }

    /// How close to the surface a chip's fill sits. Low enough to read as a tint of the list rather
    /// than a block on it, high enough that the chip still has a visible edge without a stroke.
    public static let tintRatio: Double = 1.6

    /// The floor for a chip's own text. 4.5:1, the WCAG AA threshold for body text, because a chip
    /// carries the label's NAME and a name is text. This is the one place in this file that is held to
    /// the text bar rather than `minimumRatio`.
    public static let textRatio: Double = 4.5

    private static func mix(_ a: DSColor, _ b: DSColor, _ t: Double) -> DSColor {
        DSColor(r: a.r + (b.r - a.r) * t,
                g: a.g + (b.g - a.g) * t,
                b: a.b + (b.b - a.b) * t,
                a: a.a)
    }
}
