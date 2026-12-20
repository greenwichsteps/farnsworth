import AppKit

/// The formatting a compose can apply beyond bold, italic, underline and lists (GRE-201).
///
/// Everything here is a CLOSED SET. `RichTextHTML` emits inline styles for these, and inline styles
/// are the one place outgoing HTML could carry something the user typed: a size read from a text
/// field, an alignment read from a string. Nothing here can be constructed from user input, so the
/// values that reach a `style=` attribute are only ever the ones written below.
public enum TextSize: String, CaseIterable, Identifiable, Sendable {
    case small, normal, large, huge

    public var id: String { rawValue }

    /// What the editor uses, and what the HTML says. One number, so the message that arrives looks
    /// like the message that was written.
    public var points: CGFloat {
        switch self {
        case .small: return 11
        case .normal: return 13
        case .large: return 16
        case .huge: return 20
        }
    }

    public var title: String {
        switch self {
        case .small: return "Small"
        case .normal: return "Normal"
        case .large: return "Large"
        case .huge: return "Huge"
        }
    }

    /// The size a run of this font is, for both the serializer and the toolbar's tick. Rounded,
    /// because a font can arrive at 12.999 through a trait change, and NEAREST rather than exact so
    /// a pasted 14pt run is described as something rather than silently dropped.
    public static func of(_ font: NSFont?) -> TextSize {
        guard let font else { return .normal }
        let points = font.pointSize
        return allCases.min { abs($0.points - points) < abs($1.points - points) } ?? .normal
    }
}

/// Paragraph alignment, as the four CSS values worth emitting.
public enum TextAlignment: String, CaseIterable, Identifiable, Sendable {
    case left, center, right, justify

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .left: return "Align Left"
        case .center: return "Center"
        case .right: return "Align Right"
        case .justify: return "Justify"
        }
    }

    public var systemImage: String {
        switch self {
        case .left: return "text.alignleft"
        case .center: return "text.aligncenter"
        case .right: return "text.alignright"
        case .justify: return "text.justify"
        }
    }

    public var appKit: NSTextAlignment {
        switch self {
        case .left: return .left
        case .center: return .center
        case .right: return .right
        case .justify: return .justified
        }
    }

    /// `nil` for left, because left is what a paragraph already is: emitting `text-align:left` on
    /// every line would put a style attribute on every `<div>` in every message we send.
    public var css: String? {
        self == .left ? nil : rawValue
    }

    public static func of(_ style: NSParagraphStyle?) -> TextAlignment {
        switch style?.alignment {
        case .center: return .center
        case .right: return .right
        case .justified: return .justify
        default: return .left   // `.natural` is left in every language this ships in
        }
    }
}

/// Monospaced text, which is what "code" means here.
///
/// A run rather than a paragraph, so a single identifier inside a sentence can be marked. It becomes
/// `<code>`, which every mail client renders and which carries the meaning rather than only the look
/// — a `font-family` declaration says what it should look like and nothing about what it is.
public enum CodeStyle {
    /// A function rather than a stored property: `NSFont` is not `Sendable`, and the size has to
    /// follow whatever size the run already had rather than resetting it.
    public static func font(ofSize points: CGFloat = TextSize.normal.points) -> NSFont {
        .monospacedSystemFont(ofSize: points, weight: .regular)
    }

    /// Whether a run is code. Asks the font whether it is FIXED PITCH rather than comparing names:
    /// the editor's own monospaced font, a pasted Menlo and a pasted Courier are all code, and the
    /// name of the font Apple returns is not something to depend on.
    public static func isCode(_ font: NSFont?) -> Bool {
        font?.isFixedPitch ?? false
    }
}

// MARK: GRE-548 the rest of the formatting bar
//
// Closed sets, like the ones above: each value that reaches a `style=` attribute is written here, and
// the editor records the CHOICE (a raw value on an `fw…` attribute), never a colour or a font name
// read back from the text, so a pasted run can never smuggle its own CSS into what is sent.

extension NSAttributedString.Key {
    /// A run's text colour (`TextColor` raw value). The editor's own `.foregroundColor` follows the
    /// light/dark palette, so the choice lives here and the editor paints it on top.
    static let fwTextColor = NSAttributedString.Key("fw.textColor")
    /// A run's highlight (`Highlight` raw value), painted as `.backgroundColor`.
    static let fwHighlight = NSAttributedString.Key("fw.highlight")
    /// A run's font (`FontFamily` raw value).
    static let fwFontFamily = NSAttributedString.Key("fw.fontFamily")
    /// A paragraph's indent level (Int, 1...`ParagraphIndent.maxLevel`).
    static let fwIndent = NSAttributedString.Key("fw.indent")
    /// A paragraph the user quoted on purpose (GRE-551, true): their own blockquote, never the reply's
    /// quoted original (`.fwQuote`), and sent without Gmail's quote class so no reader folds it away.
    static let fwBlockQuote = NSAttributedString.Key("fw.blockQuote")
}

/// The user's own quoted paragraphs (GRE-551): how far the editor sets them in, beside their bar.
enum BlockQuote {
    static let editorInset: CGFloat = 14
    /// Gmail's quote style, without its `gmail_quote` class: that class is what Gmail and this app's
    /// reading pane fold away. `data-fw-quote` tells this app's reading pane to leave it open too.
    static let open = "<blockquote data-fw-quote=\"own\" style=\"margin:0px 0px 0px 0.8ex;border-left:1px solid rgb(204,204,204);padding-left:1ex\">"
    /// Whether the paragraph at `location` is one.
    static func isQuoted(_ text: NSAttributedString, at location: Int) -> Bool {
        location < text.length && (text.attribute(.fwBlockQuote, at: location, effectiveRange: nil) as? Bool) == true
    }
    /// Whether a quoted run goes on past the blank line at `location`: the next line with text is
    /// quoted too. Only then is the blank line part of the quote; blank lines that merely trail one
    /// stay outside it.
    static func continues(_ text: NSAttributedString, afterBlankAt location: Int) -> Bool {
        let ns = text.string as NSString
        var at = location
        while at < ns.length, ns.character(at: at) == 0x0A { at += 1 }
        return isQuoted(text, at: at) && text.attribute(.fwListKind, at: at, effectiveRange: nil) == nil
    }
}

/// Gmail's text colours, the ones that read on white and in a dark reading pane alike.
public enum TextColor: String, CaseIterable, Identifiable, Sendable {
    case red, orange, green, blue, purple, gray
    public var id: String { rawValue }
    public var title: String { rawValue.capitalized }
    public var hex: String {
        switch self {
        case .red: "#cc0000"
        case .orange: "#e69138"
        case .green: "#38761d"
        case .blue: "#1155cc"
        case .purple: "#674ea7"
        case .gray: "#666666"
        }
    }
    var color: NSColor { NSColor(hex: hex) }
}

/// Highlighter colours (Gmail's background colours, the light ones).
public enum Highlight: String, CaseIterable, Identifiable, Sendable {
    case yellow, green, blue, pink, orange
    public var id: String { rawValue }
    public var title: String { rawValue.capitalized }
    public var hex: String {
        switch self {
        case .yellow: "#ffff00"
        case .green: "#b6d7a8"
        case .blue: "#9fc5e8"
        case .pink: "#ead1dc"
        case .orange: "#f9cb9c"
        }
    }
    var color: NSColor { NSColor(hex: hex) }
}

/// The fonts a message can be written in: every one ships with macOS and has a CSS stack that falls
/// back sensibly on a phone or in Outlook. Fixed width is Code (`CodeStyle`), not a font here.
public enum FontFamily: String, CaseIterable, Identifiable, Sendable {
    case sansSerif, serif, arial, comicSans, georgia, helvetica, palatino, tahoma, trebuchet, verdana
    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .sansSerif: "Sans Serif"
        case .serif: "Serif"
        case .arial: "Arial"
        case .comicSans: "Comic Sans"
        case .georgia: "Georgia"
        case .helvetica: "Helvetica"
        case .palatino: "Palatino"
        case .tahoma: "Tahoma"
        case .trebuchet: "Trebuchet"
        case .verdana: "Verdana"
        }
    }
    /// The family the editor shows it in; nil is the system font, the editor's default.
    var macFamily: String? {
        switch self {
        case .sansSerif: nil
        case .serif: "Times New Roman"
        case .arial: "Arial"
        case .comicSans: "Comic Sans MS"
        case .georgia: "Georgia"
        case .helvetica: "Helvetica"
        case .palatino: "Palatino"
        case .tahoma: "Tahoma"
        case .trebuchet: "Trebuchet MS"
        case .verdana: "Verdana"
        }
    }
    /// What the HTML says; nil for Sans Serif, which is what a message already is.
    public var css: String? {
        switch self {
        case .sansSerif: nil
        case .serif: "'Times New Roman',Times,serif"
        case .arial: "Arial,Helvetica,sans-serif"
        case .comicSans: "'Comic Sans MS',cursive,sans-serif"
        case .georgia: "Georgia,serif"
        case .helvetica: "Helvetica,Arial,sans-serif"
        case .palatino: "Palatino,'Palatino Linotype',serif"
        case .tahoma: "Tahoma,Verdana,sans-serif"
        case .trebuchet: "'Trebuchet MS',sans-serif"
        case .verdana: "Verdana,Geneva,sans-serif"
        }
    }
}

/// How far a paragraph is indented: Gmail's 40 px a level, a few levels deep.
public enum ParagraphIndent {
    public static let step: CGFloat = 40
    public static let maxLevel = 6
    /// The editor's indent is narrower than the sent one, as the compose window is narrower than a
    /// reading pane.
    static let editorStep: CGFloat = 24
}

extension NSColor {
    /// `#rrggbb` from the closed sets above only.
    convenience init(hex: String) {
        let v = Int(hex.dropFirst(), radix: 16) ?? 0
        self.init(srgbRed: CGFloat((v >> 16) & 0xff) / 255, green: CGFloat((v >> 8) & 0xff) / 255,
                  blue: CGFloat(v & 0xff) / 255, alpha: 1)
    }
}
