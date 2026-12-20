import AppKit

/// The formatting bar's GRE-548 actions: strikethrough, font, text colour, highlight, indent and clear
/// formatting. Each changes the selection (or, with none, what is typed next) as one undoable edit,
/// and records the user's CHOICE on an `fw…` attribute, which is what `RichTextHTML` sends.
extension NSTextView {
    /// One undoable attribute edit of `range`, announced like a keystroke so the model hears it.
    private func editAttributes(in range: NSRange, _ body: (NSTextStorage) -> Void) {
        guard isEditable, let storage = textStorage, range.length > 0,
              shouldChangeText(in: range, replacementString: nil) else { return }
        storage.beginEditing()
        body(storage)
        storage.endEditing()
        didChangeText()
    }

    /// The colour the editor writes in: the palette's (see `RichTextEditor.applyEditorColors`).
    var editorTextColor: NSColor { insertionPointColor }

    func toggleStrikethrough() {
        let range = selectedRange()
        guard range.length > 0, let storage = textStorage else {
            let on = (typingAttributes[.strikethroughStyle] as? Int ?? 0) != 0
            typingAttributes[.strikethroughStyle] = on ? 0 : NSUnderlineStyle.single.rawValue
            return
        }
        let on = (storage.attribute(.strikethroughStyle, at: range.location, effectiveRange: nil) as? Int ?? 0) != 0
        editAttributes(in: range) { $0.addAttribute(.strikethroughStyle, value: on ? 0 : NSUnderlineStyle.single.rawValue, range: range) }
    }

    /// A text colour, or nil for the default.
    func setTextColor(_ color: TextColor?) {
        let range = selectedRange()
        guard range.length > 0 else {
            typingAttributes[.fwTextColor] = color?.rawValue
            typingAttributes[.foregroundColor] = color?.color ?? editorTextColor
            return
        }
        editAttributes(in: range) { storage in
            if let color {
                storage.addAttributes([.fwTextColor: color.rawValue, .foregroundColor: color.color], range: range)
            } else {
                storage.removeAttribute(.fwTextColor, range: range)
                storage.addAttribute(.foregroundColor, value: editorTextColor, range: range)
            }
        }
    }

    /// A highlight, or nil for none.
    func setHighlight(_ mark: Highlight?) {
        let range = selectedRange()
        guard range.length > 0 else {
            typingAttributes[.fwHighlight] = mark?.rawValue
            typingAttributes[.backgroundColor] = mark?.color
            return
        }
        editAttributes(in: range) { storage in
            if let mark {
                storage.addAttributes([.fwHighlight: mark.rawValue, .backgroundColor: mark.color], range: range)
            } else {
                storage.removeAttribute(.fwHighlight, range: range)
                storage.removeAttribute(.backgroundColor, range: range)
            }
        }
    }

    /// `font` in `family`, keeping its size and its bold and italic. Code stays code.
    static func font(_ font: NSFont, inFamily family: FontFamily) -> NSFont {
        if CodeStyle.isCode(font) { return font }
        let manager = NSFontManager.shared
        let traits = manager.traits(of: font).intersection([.boldFontMask, .italicFontMask])
        var out: NSFont = family.macFamily.flatMap { NSFont(name: $0, size: font.pointSize) }
            ?? .systemFont(ofSize: font.pointSize)
        if let name = family.macFamily { out = manager.convert(out, toFamily: name) }
        if traits.contains(.boldFontMask) { out = manager.convert(out, toHaveTrait: .boldFontMask) }
        if traits.contains(.italicFontMask) { out = manager.convert(out, toHaveTrait: .italicFontMask) }
        return out
    }

    func setFontFamily(_ family: FontFamily) {
        let range = selectedRange()
        let raw: String? = family == .sansSerif ? nil : family.rawValue
        guard range.length > 0 else {
            let current = (typingAttributes[.font] as? NSFont) ?? .systemFont(ofSize: TextSize.normal.points)
            typingAttributes[.font] = Self.font(current, inFamily: family)
            typingAttributes[.fwFontFamily] = raw
            return
        }
        editAttributes(in: range) { storage in
            storage.enumerateAttribute(.font, in: range) { value, run, _ in
                let current = (value as? NSFont) ?? .systemFont(ofSize: TextSize.normal.points)
                storage.addAttribute(.font, value: Self.font(current, inFamily: family), range: run)
            }
            if let raw { storage.addAttribute(.fwFontFamily, value: raw, range: range) }
            else { storage.removeAttribute(.fwFontFamily, range: range) }
        }
    }

    /// The paragraphs the selection touches, one level in (`delta` 1) or out (-1). A list paragraph
    /// keeps its own hanging indent and is left alone.
    func indent(by delta: Int) {
        guard let storage = textStorage else { return }
        let ns = string as NSString
        let paragraphs = ns.paragraphRange(for: selectedRange())
        // An empty last line has no characters to carry an attribute: nothing to indent yet.
        guard paragraphs.length > 0 else { return }
        editAttributes(in: paragraphs) { storage in
            var at = paragraphs.location
            while at < NSMaxRange(paragraphs) {
                let paragraph = ns.paragraphRange(for: NSRange(location: at, length: 0))
                defer { at = NSMaxRange(paragraph) }
                guard paragraph.length > 0, storage.attribute(.fwListKind, at: paragraph.location, effectiveRange: nil) == nil
                else { continue }
                let level = (storage.attribute(.fwIndent, at: paragraph.location, effectiveRange: nil) as? Int) ?? 0
                let next = min(max(level + delta, 0), ParagraphIndent.maxLevel)
                let style = NSMutableParagraphStyle()
                if let existing = storage.attribute(.paragraphStyle, at: paragraph.location, effectiveRange: nil) as? NSParagraphStyle {
                    style.setParagraphStyle(existing)
                }
                style.headIndent = CGFloat(next) * ParagraphIndent.editorStep
                    + (BlockQuote.isQuoted(storage, at: paragraph.location) ? BlockQuote.editorInset : 0)
                style.firstLineHeadIndent = style.headIndent
                storage.addAttribute(.paragraphStyle, value: style, range: paragraph)
                if next > 0 { storage.addAttribute(.fwIndent, value: next, range: paragraph) }
                else { storage.removeAttribute(.fwIndent, range: paragraph) }
            }
        }
    }

    /// Quotes the paragraphs the selection touches, or unquotes them when every one already is (GRE-551).
    /// Not a list paragraph, which keeps its own indent, and never inside the reply's quoted original,
    /// which is quoted already and drawn by `QuoteDisplay`.
    func toggleBlockQuote() {
        guard let storage = textStorage else { return }
        let ns = string as NSString
        let quoteStart = RichTextHTML.quoteStart(in: storage) ?? ns.length
        var paragraphs: [NSRange] = []
        let whole = ns.paragraphRange(for: selectedRange())
        var at = whole.location
        while at < NSMaxRange(whole) {
            let paragraph = ns.paragraphRange(for: NSRange(location: at, length: 0))
            at = NSMaxRange(paragraph)
            guard paragraph.length > 0, paragraph.location < quoteStart,
                  storage.attribute(.fwListKind, at: paragraph.location, effectiveRange: nil) == nil else { continue }
            paragraphs.append(NSRange(location: paragraph.location, length: min(NSMaxRange(paragraph), quoteStart) - paragraph.location))
        }
        // The caret on an empty last line: nothing to carry the attribute yet, so the typing does.
        guard let first = paragraphs.first, let last = paragraphs.last else {
            if selectedRange().location <= quoteStart, selectedRange().location == ns.length {
                let on = (typingAttributes[.fwBlockQuote] as? Bool) == true
                typingAttributes[.fwBlockQuote] = on ? nil : true
                let style = (typingAttributes[.paragraphStyle] as? NSParagraphStyle)?.mutableCopy() as? NSMutableParagraphStyle
                    ?? NSMutableParagraphStyle()
                let level = typingAttributes[.fwIndent] as? Int ?? 0
                style.headIndent = CGFloat(level) * ParagraphIndent.editorStep + (on ? 0 : BlockQuote.editorInset)
                style.firstLineHeadIndent = style.headIndent
                typingAttributes[.paragraphStyle] = style
            }
            return
        }
        let quote = !paragraphs.allSatisfy { BlockQuote.isQuoted(storage, at: $0.location) }
        editAttributes(in: NSRange(location: first.location, length: NSMaxRange(last) - first.location)) { storage in
            for paragraph in paragraphs {
                if quote { storage.addAttribute(.fwBlockQuote, value: true, range: paragraph) }
                else { storage.removeAttribute(.fwBlockQuote, range: paragraph) }
                let style = NSMutableParagraphStyle()
                if let existing = storage.attribute(.paragraphStyle, at: paragraph.location, effectiveRange: nil) as? NSParagraphStyle {
                    style.setParagraphStyle(existing)
                }
                let level = (storage.attribute(.fwIndent, at: paragraph.location, effectiveRange: nil) as? Int) ?? 0
                style.headIndent = CGFloat(level) * ParagraphIndent.editorStep + (quote ? BlockQuote.editorInset : 0)
                style.firstLineHeadIndent = style.headIndent
                storage.addAttribute(.paragraphStyle, value: style, range: paragraph)
            }
        }
        if quote { typingAttributes[.fwBlockQuote] = true } else { typingAttributes[.fwBlockQuote] = nil }
    }

    /// Back to plain text: the body font at its normal size, no bold, italic, underline,
    /// strikethrough, colour, highlight or font. Links, lists, alignment and indent stay, as in Gmail.
    func clearFormatting() {
        let range = selectedRange()
        let plainFont = NSFont.systemFont(ofSize: TextSize.normal.points)
        let cleared: [NSAttributedString.Key] = [.underlineStyle, .strikethroughStyle, .fwTextColor, .fwHighlight,
                                                 .backgroundColor, .fwFontFamily]
        guard range.length > 0 else {
            for key in cleared { typingAttributes[key] = nil }
            typingAttributes[.font] = plainFont
            typingAttributes[.foregroundColor] = editorTextColor
            return
        }
        editAttributes(in: range) { storage in
            for key in cleared { storage.removeAttribute(key, range: range) }
            storage.addAttributes([.font: plainFont, .foregroundColor: editorTextColor], range: range)
        }
    }
}
