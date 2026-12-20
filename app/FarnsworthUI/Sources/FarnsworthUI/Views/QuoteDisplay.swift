import AppKit

/// How the editor DRAWS the quoted original (app/compose-quote-design.md §1). Display only: the text
/// keeps its "> " lines; this hides them, mutes the quote and draws a bar, all with layout-manager
/// temporary attributes and drawing, none of which enters the storage or the model.
@MainActor
enum QuoteDisplay {
    /// The "> " (or ">") that starts each quoted line, in the `.fwQuote` region.
    static func markerRanges(in text: NSAttributedString) -> [NSRange] {
        guard let start = RichTextHTML.quoteStart(in: text) else { return [] }
        let ns = text.string as NSString
        var out: [NSRange] = []
        ns.enumerateSubstrings(in: NSRange(location: start, length: ns.length - start), options: [.byLines, .substringNotRequired]) { _, line, _, _ in
            let prefix = RichTextHTML.quotePrefixLength(ns.substring(with: line))
            if prefix > 0 { out.append(NSRange(location: line.location, length: prefix)) }
        }
        return out
    }

    /// The quote region, or nil.
    static func quoteRange(in text: NSAttributedString) -> NSRange? {
        RichTextHTML.quoteStart(in: text).map { NSRange(location: $0, length: text.length - $0) }
    }

    static func mutedColor(_ palette: Palette) -> NSColor { NSColor(palette.textMuted.color) }
    static func barColor(_ palette: Palette) -> NSColor { NSColor(palette.accent.color) }

    /// How many full passes `apply` has made: a test seam, so "typing above the quote does not redraw
    /// all of it" is a count, not a timing that depends on the machine.
    static var fullPasses = 0

    /// The whole paragraph of each quoted line ("> …"), within `range` if given: what the bar runs
    /// beside and what carries the indent, so a quoted paragraph that wraps keeps both on every line.
    static func barRanges(in text: NSAttributedString, within range: NSRange? = nil) -> [NSRange] {
        guard let start = RichTextHTML.quoteStart(in: text) else { return [] }
        let ns = text.string as NSString
        let from = max(start, range?.location ?? start)
        let to = min(ns.length, range.map { $0.location + $0.length } ?? ns.length)
        guard to > from else { return [] }
        var out: [NSRange] = []
        ns.enumerateSubstrings(in: ns.paragraphRange(for: NSRange(location: from, length: to - from)),
                               options: [.byParagraphs, .substringNotRequired]) { _, para, _, _ in
            if para.location >= start, RichTextHTML.quotePrefixLength(ns.substring(with: para)) > 0 { out.append(para) }
        }
        return out
    }

    /// What is drawn muted: the attribution ("On … wrote:") and every quoted line. NOT a line the user
    /// wrote inside the quote without "> ", which is their own inline answer and is sent outside the
    /// blockquote (`RichTextHTML`); muting the whole region drew it as quoted text (GRE-568).
    static func mutedRanges(in text: NSAttributedString) -> [NSRange] {
        guard let start = RichTextHTML.quoteStart(in: text) else { return [] }
        let ns = text.string as NSString
        var out = barRanges(in: text)
        let first = ns.paragraphRange(for: NSRange(location: start, length: 0))
        if RichTextHTML.quotePrefixLength(ns.substring(with: first)) == 0,
           RichTextHTML.isAttribution(ns.substring(with: first).trimmingCharacters(in: .newlines)) {
            out.insert(first, at: 0)
        }
        return out
    }

    /// Re-applies the look: the attribution and quoted lines muted (`mutedRanges`), each marker
    /// transparent (its width is the first line's indent), a matching hanging indent on every quoted
    /// paragraph so wrapped lines line up, and, only when the fold changed, regenerated glyphs
    /// (`QuoteGlyphHider` decides per glyph).
    ///
    /// A FULL pass, so callers run it only when something it depends on changed (review, 2026-09-30:
    /// once per keystroke it cost ~40 ms under a 3,000-line quote). Temporary attributes and paragraph
    /// styles move with the text by themselves when the user types above the quote.
    static func apply(to tv: NSTextView, palette: Palette, folded: Bool) {
        guard let lm = tv.layoutManager, let storage = tv.textStorage else { return }
        fullPasses += 1
        let qtv = tv as? QuoteTextView
        qtv?.barColor = barColor(palette)
        qtv?.folded = folded
        let whole = NSRange(location: 0, length: storage.length)
        lm.removeTemporaryAttribute(.foregroundColor, forCharacterRange: whole)
        guard let quote = quoteRange(in: storage) else { tv.needsDisplay = true; return }
        if qtv?.glyphsFolded != folded {
            qtv?.glyphsFolded = folded
            lm.invalidateGlyphs(forCharacterRange: quote, changeInLength: 0, actualCharacterRange: nil)
            lm.invalidateLayout(forCharacterRange: quote, actualCharacterRange: nil)
        }
        // A folded quote's glyphs are hidden but the underlines the spell checker and autocorrection
        // leave were still drawn (GRE-570): every temporary attribute in the quote goes, the muting
        // below is put back.
        if folded { removeTemporaryAttributes(in: quote, lm: lm) }
        for range in mutedRanges(in: storage) {
            lm.addTemporaryAttribute(.foregroundColor, value: mutedColor(palette), forCharacterRange: range)
        }
        let ns = storage.string as NSString
        storage.beginEditing()
        for para in barRanges(in: storage) {
            let prefix = RichTextHTML.quotePrefixLength(ns.substring(with: para))
            let marker = NSRange(location: para.location, length: prefix)
            lm.addTemporaryAttribute(.foregroundColor, value: NSColor.clear, forCharacterRange: marker)
            let font = storage.attribute(.font, at: para.location, effectiveRange: nil) as? NSFont ?? .systemFont(ofSize: 13)
            let width = (ns.substring(with: marker) as NSString).size(withAttributes: [.font: font]).width
            let style = (storage.attribute(.paragraphStyle, at: para.location, effectiveRange: nil) as? NSParagraphStyle)?
                .mutableCopy() as? NSMutableParagraphStyle ?? NSMutableParagraphStyle()
            if style.headIndent != width || style.firstLineHeadIndent != 0 {
                style.headIndent = width
                style.firstLineHeadIndent = 0
                storage.addAttribute(.paragraphStyle, value: style, range: para)
            }
        }
        storage.endEditing()
        tv.needsDisplay = true
    }

    /// Removes every temporary attribute in `range`, whatever its key: autocorrection marks its
    /// replacements under keys AppKit does not publish.
    static func removeTemporaryAttributes(in range: NSRange, lm: NSLayoutManager) {
        var at = range.location
        let end = range.location + range.length
        while at < end {
            var effective = NSRange(location: 0, length: 0)
            let attrs = lm.temporaryAttributes(atCharacterIndex: at, effectiveRange: &effective)
            let span = NSIntersectionRange(effective, range)
            for key in attrs.keys { lm.removeTemporaryAttribute(key, forCharacterRange: span) }
            at = max(at + 1, effective.location + effective.length)
        }
    }

    /// The last character the user can reach while the quote is folded: the end of their own text,
    /// which is just before the newline that separates it from the hidden attribution (review,
    /// 2026-09-30: reaching the quote's first character put typing INTO the hidden attribution).
    static func visibleEnd(in text: NSAttributedString) -> Int? {
        guard let q = quoteRange(in: text)?.location else { return nil }
        let ns = text.string as NSString
        return (q > 0 && ns.character(at: q - 1) == 0x0A) ? q - 1 : q
    }

    /// A caret (zero-length selection) never rests inside or just before a hidden marker. One step
    /// BACK onto a marker goes to the end of the line above; anything else (a click, an arrow from
    /// another line, a step forward) goes past the marker. A selection lying wholly inside a marker
    /// (undoing a Backspace at a quoted line's start restores the marker selected, and selected text is
    /// drawn in the selection's colour, so the hidden "> " showed: GRE-569) becomes the caret after it.
    /// Any other selection is left alone.
    static func skipMarkers(_ new: NSRange, from old: NSRange, in text: NSAttributedString) -> NSRange {
        if new.length > 0 {
            let inside = markerRanges(in: text).first {
                new.location >= $0.location && new.location + new.length <= $0.location + $0.length
            }
            return inside.map { NSRange(location: $0.location + $0.length, length: 0) } ?? new
        }
        for r in markerRanges(in: text) where new.location >= r.location && new.location < r.location + r.length {
            let oneStepBack = old.length == 0 && old.location == new.location + 1 && r.location > 0
            return NSRange(location: oneStepBack ? r.location - 1 : r.location + r.length, length: 0)
        }
        return new
    }

    enum Return: Equatable { case continueQuote, splitQuote, leaveQuote(markerRange: NSRange) }

    /// What Return at `caret` does inside the quote: in the MIDDLE of a quoted line it splits the quote
    /// around a new unquoted line, as Gmail does (founder, 2026-10-02); at the end (or start) of one it
    /// continues the quote; on an empty quoted line it removes that line's marker so the user writes
    /// their own words there. Nil outside the quoted lines (the default newline).
    static func continuation(at caret: Int, in text: NSAttributedString) -> Return? {
        guard let start = RichTextHTML.quoteStart(in: text), caret > start else { return nil }
        let ns = text.string as NSString
        let line = ns.lineRange(for: NSRange(location: min(caret, max(ns.length - 1, 0)), length: 0))
        let content = ns.substring(with: line).trimmingCharacters(in: .newlines)
        let prefix = RichTextHTML.quotePrefixLength(content)
        guard prefix > 0 else { return nil }
        if content.dropFirst(prefix).trimmingCharacters(in: .whitespaces).isEmpty {
            return .leaveQuote(markerRange: NSRange(location: line.location, length: prefix))
        }
        let contentEnd = line.location + (content as NSString).length
        return caret > line.location + prefix && caret < contentEnd ? .splitQuote : .continueQuote
    }

    /// The quoted line's marker the caret sits just after, for Backspace (founder, 2026-10-02: the first
    /// Backspace takes the line out of the quote rather than silently deleting the hidden space).
    static func markerBefore(caret: Int, in text: NSAttributedString) -> NSRange? {
        markerRanges(in: text).first { $0.location + $0.length == caret }
    }

    /// `pasted`, with a "> " on every line after the first, when it lands inside a quoted line (after
    /// its marker): pasted lines stay quoted, and so does the rest of that line (founder, 2026-10-02).
    /// Nil anywhere else, and for single-line text.
    static func quotedPaste(_ pasted: String, at range: NSRange, in text: NSAttributedString) -> String? {
        let normalised = pasted.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        guard normalised.contains("\n"), let start = RichTextHTML.quoteStart(in: text), range.location > start,
              let marker = markerRanges(in: text).first(where: {
                  let line = (text.string as NSString).lineRange(for: NSRange(location: $0.location, length: 0))
                  return range.location >= $0.location + $0.length && range.location <= line.location + line.length
              }), range.location >= marker.location + marker.length else { return nil }
        let lines = normalised.components(separatedBy: "\n")
        let prefix = linePrefix(at: range.location, in: text)
        return lines.enumerated().map { i, l in i == 0 || l.hasPrefix(">") ? l : prefix + l }.joined(separator: "\n")
    }

    /// A quoted line's whole leading marker, every level of it ("> ", "> > ", ">> "), so splitting,
    /// continuing and pasting keep a nested line at its level (review, 2026-10-02).
    static func linePrefix(_ line: String) -> String {
        var end = line.startIndex
        while end < line.endIndex, line[end] == ">" {
            end = line.index(after: end)
            if end < line.endIndex, line[end] == " " { end = line.index(after: end) }
        }
        return String(line[..<end])
    }

    /// The marker of the quoted line holding `caret`, or "> " when it has none.
    static func linePrefix(at caret: Int, in text: NSAttributedString) -> String {
        let ns = text.string as NSString
        let line = ns.substring(with: ns.lineRange(for: NSRange(location: min(caret, max(ns.length - 1, 0)), length: 0)))
        let prefix = linePrefix(line)
        return prefix.isEmpty ? "> " : prefix
    }

    /// What the "•••" control says to VoiceOver.
    static func foldControlLabel(folded: Bool) -> String { folded ? "Show Quoted Text" : "Hide Quoted Text" }
}

/// The compose editor's text view: draws the quote's bar beside every line of each quoted paragraph,
/// worked out at draw time from the text on screen, so it never goes stale as the user types.
final class QuoteTextView: NSTextView {
    var barColor: NSColor = .controlAccentColor
    /// Set while the editor inserts its own quote markers, so `insertText` does not quote them again.
    private var insertingRaw = false

    /// Inserts `text` at the selection exactly as given (the editor's own "\n> " and splits).
    func insertRaw(_ text: String) {
        insertingRaw = true
        defer { insertingRaw = false }
        insertText(text, replacementRange: selectedRange())
    }

    override func insertText(_ string: Any, replacementRange: NSRange) {
        let at = replacementRange.location == NSNotFound ? selectedRange() : replacementRange
        if !insertingRaw, let storage = textStorage,
           let plain = (string as? String) ?? (string as? NSAttributedString)?.string,
           let quoted = QuoteDisplay.quotedPaste(plain, at: at, in: storage) {
            super.insertText(quoted, replacementRange: replacementRange)
            return
        }
        super.insertText(string, replacementRange: replacementRange)
    }

    /// Return and Backspace reach the editor's quote handling however they arrive: a key press goes
    /// through the delegate's `doCommandBy` first, but a direct call (a menu item, accessibility, a
    /// test) does not. Asking it again here is harmless: it handles a command or declines it.
    override func insertNewline(_ sender: Any?) {
        if delegate?.textView?(self, doCommandBy: #selector(NSResponder.insertNewline(_:))) == true { return }
        super.insertNewline(sender)
    }

    override func deleteBackward(_ sender: Any?) {
        if delegate?.textView?(self, doCommandBy: #selector(NSResponder.deleteBackward(_:))) == true { return }
        super.deleteBackward(sender)
    }

    // MARK: photos inside the text (GRE-546)

    /// Files dropped on the text that are not photos, handed to the window to attach.
    var onDropFiles: (([URL]) -> Void)?

    /// Text with photos copied, cut or dragged from a compose window: the photos cannot travel in RTFD
    /// (an `InlinePhotoAttachment` is not archivable, so they came back as nothing), so the fragment is
    /// kept here, in this process, and the pasteboard carries a token naming it (review of the
    /// 2026-11-03 merge). Only the newest copy is kept, as the pasteboard only holds the newest.
    static let fragmentType = NSPasteboard.PasteboardType("com.greenwichsteps.farnsworth.compose-fragment")
    private static var copiedFragment: (token: String, text: NSAttributedString)?

    override func writeSelection(to pboard: NSPasteboard, types: [NSPasteboard.PasteboardType]) -> Bool {
        let wrote = super.writeSelection(to: pboard, types: types)
        let range = selectedRange()
        guard wrote, let storage = textStorage, range.length > 0, !photos(in: range).isEmpty else { return wrote }
        let token = UUID().uuidString
        Self.copiedFragment = (token, storage.attributedSubstring(from: range))
        pboard.addTypes([Self.fragmentType], owner: nil)
        pboard.setString(token, forType: Self.fragmentType)
        return wrote
    }

    /// The fragment `pboard` names, if this process copied it, each photo under a new Content-ID: a copy
    /// beside the original is its own photo, and may be given its own size.
    private func copiedFragment(on pboard: NSPasteboard) -> NSAttributedString? {
        guard let token = pboard.string(forType: Self.fragmentType), let copied = Self.copiedFragment,
              copied.token == token else { return nil }
        let fragment = NSMutableAttributedString(attributedString: copied.text)
        fragment.enumerateAttribute(.attachment, in: NSRange(location: 0, length: fragment.length)) { value, run, _ in
            guard let photo = (value as? InlinePhotoAttachment)?.inline,
                  let fresh = photo.copiedAsNewPhoto() else { return }
            fragment.addAttribute(.attachment, value: InlinePhotoAttachment(fresh), range: run)
        }
        return fragment
    }

    private func insertFragment(_ fragment: NSAttributedString, replacing range: NSRange) -> Bool {
        guard isEditable, let storage = textStorage, shouldChangeText(in: range, replacementString: fragment.string)
        else { return false }
        storage.replaceCharacters(in: range, with: fragment)
        didChangeText()
        setSelectedRange(NSRange(location: range.location + fragment.length, length: 0))
        return true
    }

    /// A photo on the pasteboard goes in where the caret is; anything else pastes as before.
    override func paste(_ sender: Any?) {
        if let fragment = copiedFragment(on: .general), insertFragment(fragment, replacing: selectedRange()) { return }
        if isEditable, let photos = PhotoSource.photos(from: .general) {
            insertPhotos(photos, replacing: selectedRange())
            return
        }
        super.paste(sender)
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        if isEditable, !PhotoSource.fileURLs(sender.draggingPasteboard).isEmpty { return .copy }
        return super.draggingEntered(sender)
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        if isEditable, !PhotoSource.fileURLs(sender.draggingPasteboard).isEmpty { return .copy }
        return super.draggingUpdated(sender)
    }

    /// Photos dropped on the text go in where they are dropped (Apple Mail); other files attach, as
    /// a drop anywhere else on the window does.
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let urls = PhotoSource.fileURLs(sender.draggingPasteboard)
        guard !urls.isEmpty else { return super.performDragOperation(sender) }
        guard isEditable else { return false }
        let images = urls.filter(PhotoSource.isImageFile)
        let photos = images.compactMap(PhotoSource.photo(at:))
        if !photos.isEmpty {
            let at = characterIndexForInsertion(at: convert(sender.draggingLocation, from: nil))
            insertPhotos(photos, replacing: NSRange(location: at, length: 0))
        }
        let others = urls.filter { !PhotoSource.isImageFile($0) }
        if !others.isEmpty { onDropFiles?(others) }
        return true
    }

    /// Clicking a photo selects it (founder, 2026-11-03), so the formatting bar can offer its size;
    /// a click anywhere else behaves as before.
    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 1, let hit = photo(at: convert(event.locationInWindow, from: nil)) {
            window?.makeFirstResponder(self)
            setSelectedRange(hit.range)
            return
        }
        super.mouseDown(with: event)
    }

    /// Right-clicking a photo offers its size, Apple Mail's Image Size, above the usual items.
    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = super.menu(for: event) ?? NSMenu()
        guard isEditable, let hit = photo(at: convert(event.locationInWindow, from: nil)) else { return menu }
        setSelectedRange(hit.range)
        let sizes = NSMenu()
        for size in PhotoSize.allCases {
            let item = NSMenuItem(title: size.title, action: #selector(resizeSelectedPhoto(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = size.rawValue
            item.state = size == hit.photo.size ? .on : .off
            // A size that would not change it is shown, but off (founder, 2026-11-03: a reopened
            // draft's photo "did nothing"): its draft holds only the shrunk copy.
            item.isEnabled = size == hit.photo.size || hit.photo.canResize(to: size)
            sizes.addItem(item)
        }
        if PhotoSize.allCases.contains(where: { $0 != hit.photo.size && !hit.photo.canResize(to: $0) }) {
            sizes.addItem(.separator())
            let note = NSMenuItem(title: "This photo was saved at \(hit.photo.pixelWidth) × \(hit.photo.pixelHeight), so it can't be made larger.",
                                  action: nil, keyEquivalent: "")
            note.isEnabled = false
            sizes.addItem(note)
        }
        let item = NSMenuItem(title: "Image Size", action: nil, keyEquivalent: "")
        item.submenu = sizes
        menu.insertItem(item, at: 0)
        menu.insertItem(.separator(), at: 1)
        return menu
    }

    @objc private func resizeSelectedPhoto(_ item: NSMenuItem) {
        guard let raw = item.representedObject as? String, let size = PhotoSize(rawValue: raw) else { return }
        resizePhotos(to: size)
    }

    /// Multi-line text pasted into a quoted line goes in as quoted plain text (`QuoteDisplay.quotedPaste`).
    override func readSelection(from pboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        // A drag within the text reads here, at the drop point: photos and all.
        if let fragment = copiedFragment(on: pboard) { return insertFragment(fragment, replacing: selectedRange()) }
        // Only a TEXT paste (review, 2026-10-02): files also carry their names as a string, and must
        // keep the text view's own handling.
        if type == .string || type == .rtf || type == .rtfd || type == .html,
           let storage = textStorage, let plain = pboard.string(forType: .string),
           QuoteDisplay.quotedPaste(plain, at: selectedRange(), in: storage) != nil {
            insertText(plain, replacementRange: selectedRange())
            return true
        }
        return super.readSelection(from: pboard, type: type)
    }
    /// Display state set by `QuoteDisplay.apply`.
    var folded = false

    /// No spelling marks inside a folded quote: its text is hidden, but an underline would still be
    /// drawn where it sits (GRE-570). The part of the range above the quote is checked as usual.
    override func setSpellingState(_ value: Int, range charRange: NSRange) {
        guard folded, let storage = textStorage, let start = RichTextHTML.quoteStart(in: storage),
              charRange.location + charRange.length > start else {
            return super.setSpellingState(value, range: charRange)
        }
        guard charRange.location < start else { return }
        super.setSpellingState(value, range: NSRange(location: charRange.location, length: start - charRange.location))
    }
    /// The fold state the glyphs were last generated for, so only a fold change regenerates them.
    var glyphsFolded: Bool?

    /// The bar beside the user's own quoted paragraphs (GRE-551): grey, as Gmail draws a quote.
    var ownQuoteBarColor: NSColor = .tertiaryLabelColor

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        drawSelectedPhotoTint(in: dirtyRect)
    }

    /// A selected photo is tinted with the selection colour (live check, 2026-11-04): the selection is
    /// painted behind the text, and an opaque photo covers it, so a selected photo looked unselected.
    private func drawSelectedPhotoTint(in rect: NSRect) {
        guard let lm = layoutManager, let tc = textContainer, let storage = textStorage else { return }
        let all = NSRange(location: 0, length: storage.length)
        let selected = selectedRanges.map(\.rangeValue).map { NSIntersectionRange($0, all) }.filter { $0.length > 0 }
        guard !selected.isEmpty else { return }
        let active = window?.isKeyWindow == true && window?.firstResponder === self
        (active ? NSColor.selectedTextBackgroundColor : NSColor.unemphasizedSelectedTextBackgroundColor)
            .withAlphaComponent(0.5).setFill()
        for range in selected {
            storage.enumerateAttribute(.attachment, in: range) { value, run, _ in
                guard value is InlinePhotoAttachment else { return }
                // One box per photo: adjacent photos may sit on different lines.
                for index in run.location..<(run.location + run.length) {
                    let glyphs = lm.glyphRange(forCharacterRange: NSRange(location: index, length: 1), actualCharacterRange: nil)
                    let box = lm.boundingRect(forGlyphRange: glyphs, in: tc)
                        .offsetBy(dx: textContainerOrigin.x, dy: textContainerOrigin.y)
                    if box.intersects(rect) { box.fill(using: .sourceOver) }
                }
            }
        }
    }

    override func drawBackground(in rect: NSRect) {
        super.drawBackground(in: rect)
        guard let lm = layoutManager, let tc = textContainer, let storage = textStorage else { return }
        let visibleGlyphs = lm.glyphRange(forBoundingRect: rect.offsetBy(dx: -textContainerOrigin.x, dy: -textContainerOrigin.y), in: tc)
        let visibleChars = lm.characterRange(forGlyphRange: visibleGlyphs, actualGlyphRange: nil)
        drawOwnQuoteBars(in: visibleChars, lm: lm, tc: tc, storage: storage)
        guard !folded else { return }
        barColor.setFill()
        for chars in QuoteDisplay.barRanges(in: storage, within: visibleChars) {
            let glyphs = lm.glyphRange(forCharacterRange: chars, actualCharacterRange: nil)
            guard glyphs.length > 0 else { continue }
            lm.enumerateLineFragments(forGlyphRange: glyphs) { fragment, _, _, _, _ in
                let x = self.textContainerOrigin.x + fragment.minX + tc.lineFragmentPadding
                NSRect(x: x, y: self.textContainerOrigin.y + fragment.minY, width: 2, height: fragment.height).fill()
            }
        }
    }
}

extension QuoteTextView {
    /// A bar at the left of each line of every paragraph the user quoted, just inside its indent.
    func drawOwnQuoteBars(in chars: NSRange, lm: NSLayoutManager, tc: NSTextContainer, storage: NSTextStorage) {
        guard chars.length > 0 || storage.length > 0 else { return }
        let range = NSIntersectionRange(chars, NSRange(location: 0, length: storage.length))
        ownQuoteBarColor.setFill()
        storage.enumerateAttribute(.fwBlockQuote, in: range) { value, run, _ in
            guard (value as? Bool) == true else { return }
            let glyphs = lm.glyphRange(forCharacterRange: run, actualCharacterRange: nil)
            guard glyphs.length > 0 else { return }
            let style = storage.attribute(.paragraphStyle, at: run.location, effectiveRange: nil) as? NSParagraphStyle
            let inset = (style?.headIndent ?? BlockQuote.editorInset) - BlockQuote.editorInset
            lm.enumerateLineFragments(forGlyphRange: glyphs) { fragment, _, _, _, _ in
                let x = self.textContainerOrigin.x + fragment.minX + tc.lineFragmentPadding + max(inset, 0) + 2
                NSRect(x: x, y: self.textContainerOrigin.y + fragment.minY, width: 2, height: fragment.height).fill()
            }
        }
    }
}

/// Whether the quote is folded, per compose window (display only; never what is sent).
@Observable @MainActor
final class QuoteFold {
    var folded: Bool
    init(folded: Bool) { self.folded = folded }
}

extension QuoteDisplay {
    /// While folded, nothing may touch the hidden quote or the newline that separates it from the
    /// user's text: an edit must end at or before `visibleEnd`.
    static func allowsEdit(_ range: NSRange, in text: NSAttributedString, folded: Bool) -> Bool {
        guard folded, let limit = visibleEnd(in: text) else { return true }
        return range.location + range.length <= limit
    }

    /// While folded, a selection never reaches past the end of the visible text (Select All selects
    /// what is shown).
    static func clampSelection(_ range: NSRange, in text: NSAttributedString, folded: Bool) -> NSRange {
        guard folded, let limit = visibleEnd(in: text) else { return range }
        let start = min(range.location, limit)
        let end = min(range.location + range.length, limit)
        return NSRange(location: start, length: end - start)
    }
}

/// Lays the folded quote out as null glyphs: no space, nothing drawn. The characters stay.
@MainActor
final class QuoteGlyphHider: NSObject, @preconcurrency NSLayoutManagerDelegate {
    let fold: QuoteFold
    init(fold: QuoteFold) { self.fold = fold }

    func layoutManager(_ lm: NSLayoutManager, shouldGenerateGlyphs glyphs: UnsafePointer<CGGlyph>,
                       properties props: UnsafePointer<NSLayoutManager.GlyphProperty>,
                       characterIndexes: UnsafePointer<Int>, font: NSFont,
                       forGlyphRange range: NSRange) -> Int {
        guard fold.folded, let storage = lm.textStorage, let q = QuoteDisplay.quoteRange(in: storage) else { return 0 }
        var changed = Array(UnsafeBufferPointer(start: props, count: range.length))
        var any = false
        for i in 0..<range.length where characterIndexes[i] >= q.location {
            changed[i] = .null; any = true
        }
        guard any else { return 0 }
        lm.setGlyphs(glyphs, properties: changed, characterIndexes: characterIndexes, font: font, forGlyphRange: range)
        return range.length
    }
}
