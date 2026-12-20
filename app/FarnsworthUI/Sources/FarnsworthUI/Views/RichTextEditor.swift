import SwiftUI
import AppKit

/// Shared handle to the live `NSTextView` backing a `RichTextEditor`, so a sibling SwiftUI
/// toolbar can drive bold/italic/underline/link without reaching into the representable's
/// private `Coordinator`. Weak: the text view's lifetime is owned by the `NSScrollView` /
/// SwiftUI view graph, never by this controller.
///
/// Callers that pair `RichTextEditor` with `RichTextFormatToolbar` MUST hold ONE controller in
/// `@State` and pass the same instance to both — `RichTextEditor`'s default value exists only
/// so `RichTextEditor(text:)` compiles standalone; a fresh default is created on every body
/// evaluation and would desync from a toolbar built off a different instance.
@MainActor final class RichTextEditingController {
    weak var textView: NSTextView?
    /// The photo the selection is on, for the formatting bar's Image Size (GRE-546).
    let photoSelection = PhotoSelection()

    /// The text view's delegate's answer for an edit of `range` (the quote fold's guard lives there).
    static func mayEdit(_ range: NSRange, in tv: NSTextView) -> Bool {
        tv.delegate?.textView?(tv, shouldChangeTextIn: range, replacementString: nil) ?? true
    }

    /// Make the text view first responder. The body is an NSTextView inside an NSViewRepresentable,
    /// so SwiftUI's @FocusState cannot reach it and this is the only route (GRE-468 spec §6).
    /// Focus the body. `caretAtStart` puts the insertion point at the top, which is where a reply is
    /// written (GRE-482): `focus()` alone only makes the view first responder, and NSTextView leaves the
    /// insertion point at the END of whatever was set, so the user typed under the quoted original.
    func focus(caretAtStart: Bool = false) {
        guard let tv = textView else { return }
        tv.window?.makeFirstResponder(tv)
        if caretAtStart { RichTextEditor.placeCaretAtStart(tv) }
    }

    /// Files dropped on the text that are not photos (GRE-546): the window attaches them.
    var onDropFiles: (([URL]) -> Void)? {
        didSet { (textView as? QuoteTextView)?.onDropFiles = onDropFiles }
    }

    /// Photos chosen in an open panel, into the text where the caret is (GRE-546).
    func choosePhotos() {
        guard let tv = textView, tv.isEditable else { return }
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.image]
        guard panel.runModal() == .OK else { return }
        tv.window?.makeFirstResponder(tv)
        tv.insertPhotos(panel.urls.compactMap(PhotoSource.photo(at:)), replacing: tv.selectedRange())
    }

    /// The selected photos, or all of them, at `size`.
    func resizePhotos(to size: PhotoSize) { textView?.resizePhotos(to: size) }

    func toggleBold() { toggleTrait(.boldFontMask) }
    func toggleItalic() { toggleTrait(.italicFontMask) }

    func toggleUnderline() {
        guard let tv = textView, let storage = tv.textStorage else { return }
        let range = tv.selectedRange()
        guard range.length > 0 else {
            let current = (tv.typingAttributes[.underlineStyle] as? Int) ?? 0
            var typing = tv.typingAttributes
            typing[.underlineStyle] = current == 0 ? NSUnderlineStyle.single.rawValue : 0
            tv.typingAttributes = typing
            return
        }
        let current = (storage.attribute(.underlineStyle, at: range.location, effectiveRange: nil) as? Int) ?? 0
        let newValue = current == 0 ? NSUnderlineStyle.single.rawValue : 0
        storage.beginEditing()
        storage.addAttribute(.underlineStyle, value: newValue, range: range)
        storage.endEditing()
        tv.didChangeText()
    }

    func applyLink(urlString: String) {
        guard let tv = textView, let storage = tv.textStorage else { return }
        let range = tv.selectedRange()
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard range.length > 0, !trimmed.isEmpty, let url = URL(string: trimmed) else { return }
        storage.beginEditing()
        storage.addAttribute(.link, value: url, range: range)
        storage.endEditing()
        tv.didChangeText()
    }

    /// Applies or removes list formatting (bullet/numbered) on the paragraph(s) touching the
    /// current selection. If EVERY touched paragraph already has this exact list kind, the call
    /// REMOVES list formatting from all of them; otherwise it APPLIES this kind to all of them
    /// (renumbering an "ol" run from 1, top to bottom). See `ListEditing` below for the marker/
    /// attribute mechanics shared with Return continue/exit in `Coordinator`.
    func toggleList(ordered: Bool) {
        guard let tv = textView, let storage = tv.textStorage else { return }
        let kind = ordered ? "ol" : "ul"
        let ns = tv.string as NSString
        let originalSelection = tv.selectedRange()
        let paraRange = ns.paragraphRange(for: originalSelection)
        // These write the storage directly, so they ask the editor's own edit guard first: a folded
        // quote must not be listed (review, 2026-09-30).
        guard Self.mayEdit(paraRange, in: tv) else { return }

        var paras: [NSRange] = []
        ns.enumerateSubstrings(in: paraRange, options: [.byParagraphs]) { _, r, _, _ in paras.append(r) }
        if paras.isEmpty { paras = [paraRange] }   // empty document / empty line: nothing to split

        let allAlready = paras.allSatisfy { r in
            r.length > 0 && (storage.attribute(.fwListKind, at: r.location, effectiveRange: nil) as? String) == kind
        }

        storage.beginEditing()
        var delta = 0
        if allAlready {
            // REMOVE. Back-to-front: deleting a marker only shifts locations >= its own
            // paragraph, so processing the LAST paragraph first keeps every not-yet-processed
            // (earlier) paragraph's range valid — the prime range-shift correctness point.
            for r in paras.reversed() {
                let removed = ListEditing.removeListFormatting(paragraph: r, storage: storage)
                if r.location <= originalSelection.location { delta -= removed }
            }
        } else {
            // APPLY. Numbers are assigned by original document-order index (i + 1) so an "ol"
            // run always reads 1, 2, 3… top to bottom, but the MUTATIONS still run back-to-front
            // for the same range-safety reason as removal above.
            let style = ListEditing.hangingIndentStyle()
            let baseFont = (tv.typingAttributes[.font] as? NSFont) ?? tv.font ?? .systemFont(ofSize: 13)
            for (i, r) in paras.enumerated().reversed() {
                // A paragraph converting FROM the other list kind (e.g. bullet -> numbered)
                // already carries a marker; strip it first so the new one isn't glued onto it.
                let hasStaleMarker = r.length > 0
                    && (storage.attribute(.fwListMarker, at: r.location, effectiveRange: nil) as? Bool) == true
                let strippedLength = hasStaleMarker
                    ? ListEditing.removeListFormatting(paragraph: r, storage: storage) : 0
                let bareParagraph = NSRange(location: r.location, length: r.length - strippedLength)
                let inserted = ListEditing.applyListFormatting(
                    paragraph: bareParagraph, kind: kind, number: i + 1, style: style, font: baseFont, storage: storage)
                if r.location <= originalSelection.location { delta += inserted - strippedLength }
            }
        }
        storage.endEditing()
        tv.didChangeText()

        let newLocation = max(0, min(storage.length, originalSelection.location + delta))
        let newLength = max(0, min(storage.length - newLocation, originalSelection.length))
        tv.setSelectedRange(NSRange(location: newLocation, length: newLength))

        // typingAttributes is a SEPARATE dict from the storage's attributes and does not auto-
        // sync on a programmatic selection change, so keep it in sync explicitly — otherwise text
        // typed immediately after a toggle would carry (or fail to carry) fwListKind and silently
        // desync from what the paragraph itself now says.
        var typing = tv.typingAttributes
        if allAlready {
            typing.removeValue(forKey: .fwListKind)
            typing.removeValue(forKey: .fwListMarker)
            typing[.paragraphStyle] = NSParagraphStyle.default
        } else {
            typing[.fwListKind] = kind
            typing[.paragraphStyle] = ListEditing.hangingIndentStyle()
            typing.removeValue(forKey: .fwListMarker)
        }
        tv.typingAttributes = typing
    }

    // MARK: alignment, size and code (GRE-201)

    /// Alignment is a PARAGRAPH property, so it applies to every paragraph the selection touches,
    /// not to the selected characters. That is what `paragraphRange(for:)` is for, and it is the
    /// same shape `toggleList` uses.
    func setAlignment(_ alignment: TextAlignment) {
        guard let tv = textView, let storage = tv.textStorage else { return }
        let range = (tv.string as NSString).paragraphRange(for: tv.selectedRange())
        guard Self.mayEdit(range, in: tv) else { return }
        let style = NSMutableParagraphStyle()
        // Copied from what is already there rather than built fresh: a list paragraph carries a
        // hanging indent (`toggleList`), and replacing the whole style would silently un-indent it.
        if range.length > 0,
           let existing = storage.attribute(.paragraphStyle, at: range.location,
                                            effectiveRange: nil) as? NSParagraphStyle {
            style.setParagraphStyle(existing)
        }
        style.alignment = alignment.appKit
        storage.beginEditing()
        storage.addAttribute(.paragraphStyle, value: style, range: range)
        storage.endEditing()
        // Typing attributes too, or the next paragraph reverts the moment the user presses Return.
        tv.typingAttributes[.paragraphStyle] = style
        tv.didChangeText()
    }

    /// The size of the selection, or of what is about to be typed. Read by the toolbar so the menu
    /// can tick the current one.
    var currentTextSize: TextSize {
        guard let tv = textView else { return .normal }
        let range = tv.selectedRange()
        if range.length > 0, let storage = tv.textStorage {
            return TextSize.of(storage.attribute(.font, at: range.location, effectiveRange: nil) as? NSFont)
        }
        return TextSize.of(tv.typingAttributes[.font] as? NSFont)
    }

    func setTextSize(_ size: TextSize) {
        applyToFont { font in
            // `convert(_:toSize:)` rather than a new font, so bold, italic and monospace survive a
            // size change. Building one from the family name loses every trait the run had.
            NSFontManager.shared.convert(font, toSize: size.points)
        }
    }

    var isCode: Bool {
        guard let tv = textView else { return false }
        let range = tv.selectedRange()
        if range.length > 0, let storage = tv.textStorage {
            return CodeStyle.isCode(storage.attribute(.font, at: range.location, effectiveRange: nil) as? NSFont)
        }
        return CodeStyle.isCode(tv.typingAttributes[.font] as? NSFont)
    }

    /// Monospaced on, or back to the body font at the same size. Toggling keeps the SIZE, because
    /// marking a word as code is not a request to resize it.
    func toggleCode() {
        let turningOn = !isCode
        applyToFont { font in
            turningOn ? CodeStyle.font(ofSize: font.pointSize)
                      : .systemFont(ofSize: font.pointSize)
        }
    }

    /// Runs `transform` over every font in the selection, or over the typing attributes when there
    /// is none. Shared by size and code because they are the same operation on different axes, and
    /// because doing it per RUN is what preserves a selection that is partly bold.
    private func applyToFont(_ transform: (NSFont) -> NSFont) {
        guard let tv = textView, let storage = tv.textStorage else { return }
        let range = tv.selectedRange()
        guard range.length > 0 else {
            let current = (tv.typingAttributes[.font] as? NSFont) ?? .systemFont(ofSize: TextSize.normal.points)
            tv.typingAttributes[.font] = transform(current)
            return
        }
        storage.beginEditing()
        storage.enumerateAttribute(.font, in: range, options: []) { value, runRange, _ in
            let current = (value as? NSFont) ?? .systemFont(ofSize: TextSize.normal.points)
            storage.addAttribute(.font, value: transform(current), range: runRange)
        }
        storage.endEditing()
        tv.didChangeText()
    }

    private func toggleTrait(_ trait: NSFontTraitMask) {
        guard let tv = textView else { return }
        let manager = NSFontManager.shared
        let range = tv.selectedRange()

        if range.length > 0, let storage = tv.textStorage {
            storage.beginEditing()
            storage.enumerateAttribute(.font, in: range, options: []) { value, subrange, _ in
                let font = (value as? NSFont) ?? tv.font ?? .systemFont(ofSize: 13)
                let hasTrait = manager.traits(of: font).contains(trait)
                let newFont = hasTrait ? manager.convert(font, toNotHaveTrait: trait)
                                        : manager.convert(font, toHaveTrait: trait)
                storage.addAttribute(.font, value: newFont, range: subrange)
            }
            storage.endEditing()
            tv.didChangeText()
        }

        // Update typing attributes too, so the trait carries into text typed next (whether or
        // not there was a selection to restyle above).
        let baseFont = (tv.typingAttributes[.font] as? NSFont) ?? tv.font ?? .systemFont(ofSize: 13)
        let hasTrait = manager.traits(of: baseFont).contains(trait)
        let newTypingFont = hasTrait ? manager.convert(baseFont, toNotHaveTrait: trait)
                                      : manager.convert(baseFont, toHaveTrait: trait)
        var typing = tv.typingAttributes
        typing[.font] = newTypingFont
        tv.typingAttributes = typing
    }
}

/// Shared list-editing primitives used by both `RichTextEditingController.toggleList(ordered:)`
/// and `RichTextEditor.Coordinator.textView(_:doCommandBy:)` (Return continue/exit), so the
/// marker/attribute mechanics live in exactly one place. A plain namespace, not a class: both
/// callers already run on the main actor and there is no shared state to hold.
private enum ListEditing {
    /// The hanging-indent paragraph style every list paragraph carries: the marker ("•\t" /
    /// "N.\t") sits at column 0, a tab stop at 24 puts the item's text at column 24, and
    /// `headIndent` keeps any WRAPPED line of that same item aligned to the same column 24.
    static func hangingIndentStyle() -> NSParagraphStyle {
        let style = NSMutableParagraphStyle()
        style.headIndent = 24
        style.firstLineHeadIndent = 0
        style.tabStops = [NSTextTab(textAlignment: .left, location: 24, options: [:])]
        style.defaultTabInterval = 24
        return style
    }

    /// Length of the leading `fwListMarker` run at the start of `paragraph`, or 0 if there is
    /// none (defensive — every list paragraph should have one; the user can delete it by hand,
    /// the accepted "marker-as-text editability" jank).
    static func markerLength(in paragraph: NSRange, storage: NSTextStorage) -> Int {
        guard paragraph.length > 0, paragraph.location < storage.length else { return 0 }
        guard (storage.attribute(.fwListMarker, at: paragraph.location, effectiveRange: nil) as? Bool) == true
        else { return 0 }
        var markerRange = NSRange(location: 0, length: 0)
        _ = storage.attribute(.fwListMarker, at: paragraph.location, longestEffectiveRange: &markerRange, in: paragraph)
        return markerRange.length
    }

    /// Strips list formatting (fwListKind + the leading fwListMarker run + paragraph style) from
    /// one paragraph. `paragraph` must be the paragraph's CURRENT range (including any marker).
    /// Returns the number of characters deleted (the marker's length, or 0 if it had none), so a
    /// caller can adjust a caret/selection that sat at or after `paragraph.location`.
    @discardableResult
    static func removeListFormatting(paragraph: NSRange, storage: NSTextStorage) -> Int {
        guard paragraph.length > 0, paragraph.location < storage.length else { return 0 }
        let removed = markerLength(in: paragraph, storage: storage)
        if removed > 0 {
            storage.deleteCharacters(in: NSRange(location: paragraph.location, length: removed))
        }
        let remainingLength = paragraph.length - removed
        guard remainingLength > 0 else { return removed }
        let remainingRange = NSRange(location: paragraph.location, length: remainingLength)
        storage.removeAttribute(.fwListKind, range: remainingRange)
        storage.addAttribute(.paragraphStyle, value: NSParagraphStyle.default, range: remainingRange)
        return removed
    }

    /// Inserts a marker run (`"•\t"` / `"N.\t"`) at `paragraph.location` and tags the whole
    /// paragraph (marker + original content) with `fwListKind` + the hanging-indent style.
    /// `paragraph` must already be marker-free (callers strip any stale marker first). Returns
    /// the inserted marker's length, so a caller can adjust a caret/selection that sat at or
    /// after `paragraph.location`.
    @discardableResult
    static func applyListFormatting(
        paragraph: NSRange, kind: String, number: Int, style: NSParagraphStyle, font: NSFont, storage: NSTextStorage
    ) -> Int {
        let marker = kind == "ol" ? "\(number).\t" : "\u{2022}\t"
        let markerAttrs: [NSAttributedString.Key: Any] = [
            .fwListMarker: true,
            .fwListKind: kind,
            .paragraphStyle: style,
            .font: font,
        ]
        let markerString = NSAttributedString(string: marker, attributes: markerAttrs)
        storage.insert(markerString, at: paragraph.location)
        let markerLength = (marker as NSString).length
        let fullRange = NSRange(location: paragraph.location, length: paragraph.length + markerLength)
        storage.addAttribute(.fwListKind, value: kind, range: fullRange)
        storage.addAttribute(.paragraphStyle, value: style, range: fullRange)
        return markerLength
    }

    /// Count of contiguous "ol" list paragraphs ending at (and including) `paragraph`, walking
    /// backward through same-kind paragraphs until a non-"ol" paragraph or the start of the
    /// document. `paragraph` itself must already be an "ol" list paragraph. A NEW item continuing
    /// this run numbers itself `count + 1`. Renumbering earlier items on a mid-list insert/delete
    /// is out of scope (deferred; a fresh `toggleList` re-toggle renumbers the whole block).
    static func contiguousOrderedCount(endingAt paragraph: NSRange, storage: NSTextStorage, in ns: NSString) -> Int {
        var count = 1   // `paragraph` itself
        var cursor = paragraph.location
        while cursor > 0 {
            let priorRange = ns.paragraphRange(for: NSRange(location: cursor - 1, length: 0))
            guard priorRange.location < cursor,
                  (storage.attribute(.fwListKind, at: priorRange.location, effectiveRange: nil) as? String) == "ol"
            else { break }
            count += 1
            cursor = priorRange.location
        }
        return count
    }
}

/// AppKit `NSTextView` wrapped for SwiftUI, backing the compose body (`ComposeModel.body`).
/// The coordinator pushes user edits into `text` on every keystroke; `updateNSView` only pushes
/// EXTERNAL changes back in (prefill / a programmatic reset from `ComposeModel`), guarded by
/// `editing` so the coordinator's own edit does not echo back into the text view mid-keystroke
/// and fight the cursor / selection.
struct RichTextEditor: NSViewRepresentable {
    @Binding var text: NSAttributedString
    var controller: RichTextEditingController = RichTextEditingController()
    /// Whether the quoted original is folded (app/compose-quote-design.md §2). Nil: never folded.
    var quoteFold: QuoteFold? = nil
    @Environment(\.palette) private var palette

    /// Put the insertion point at the very top of the body.
    ///
    /// A zero-length range on purpose: selecting the body instead would make the first keystroke delete
    /// the quoted original. `ComposeModel.quote` starts the body with two newlines, so position 0 is the
    /// blank line the reply belongs on, above the "On ... wrote:" header.
    static func placeCaretAtStart(_ tv: NSTextView) {
        tv.setSelectedRange(NSRange(location: 0, length: 0))
        tv.scrollRangeToVisible(NSRange(location: 0, length: 0))
    }

    /// The NSTextView is transparent over the dark compose surface (`scroll.drawsBackground = false`),
    /// so its text must take the palette's text color or it falls back to a dark default -> unreadable
    /// in dark mode. Display-only: `RichTextHTML` does not serialize color, so the SENT HTML is
    /// unchanged. Applied at creation and whenever prefill text is pushed in.
    static func applyEditorColors(_ tv: NSTextView, palette: Palette) {
        let color = NSColor(palette.text.color)
        tv.textColor = color
        tv.insertionPointColor = color
        // `textColor` paints EVERY character, so a chosen text colour (GRE-548) is painted back on.
        if let storage = tv.textStorage, storage.length > 0 {
            storage.enumerateAttribute(.fwTextColor, in: NSRange(location: 0, length: storage.length)) { value, range, _ in
                if let raw = value as? String, let chosen = TextColor(rawValue: raw) {
                    storage.addAttribute(.foregroundColor, value: chosen.color, range: range)
                }
            }
        }
        var typing = tv.typingAttributes
        typing[.foregroundColor] = (typing[.fwTextColor] as? String).flatMap(TextColor.init(rawValue:))?.color ?? color
        tv.typingAttributes = typing
    }

    func makeCoordinator() -> Coordinator { Coordinator(text: $text) }

    func makeNSView(context: Context) -> NSScrollView {
        // TextKit 1 on purpose (app/compose-quote-design.md §1): the quote's look is layout-manager
        // temporary attributes and a bar drawn beside its line fragments.
        let tv = QuoteTextView(usingTextLayoutManager: false)
        tv.isRichText = true
        tv.isEditable = true
        tv.isSelectable = true
        tv.allowsUndo = true
        // MEASURED on a bare `NSTextView`, not assumed: continuous spell checking and automatic link
        // detection are OFF by default, while grammar checking, autocorrect and the smart quote and
        // dash substitutions are already ON. So red squiggles and "typing a URL makes a link" are the
        // two that cost a line each, and the system-convention substitutions are left alone.
        tv.isContinuousSpellCheckingEnabled = true
        tv.isAutomaticLinkDetectionEnabled = true
        tv.delegate = context.coordinator
        tv.textStorage?.setAttributedString(text)
        context.coordinator.lastSynced = text
        tv.font = .systemFont(ofSize: 13)
        tv.textContainerInset = NSSize(width: 8, height: 8)
        tv.isVerticallyResizable = true
        tv.isHorizontallyResizable = false
        tv.autoresizingMask = [.width]
        tv.textContainer?.widthTracksTextView = true
        Self.applyEditorColors(tv, palette: palette)
        context.coordinator.palette = palette
        context.coordinator.editorColor = NSColor(palette.text.color)
        context.coordinator.fold = quoteFold
        if let quoteFold {
            // Strong on the coordinator: a layout manager holds its delegate weakly.
            let hider = QuoteGlyphHider(fold: quoteFold)
            context.coordinator.hider = hider
            tv.layoutManager?.delegate = hider
        }
        context.coordinator.applyQuoteLook(to: tv, force: true)
        context.coordinator.textView = tv
        context.coordinator.photoSelection = controller.photoSelection
        controller.textView = tv
        tv.onDropFiles = controller.onDropFiles
        // File drops on the text (GRE-546): photos go in where dropped, other files attach.
        tv.registerForDraggedTypes([.fileURL])

        let scroll = NSScrollView()
        scroll.documentView = tv
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        return scroll
    }

    func updateNSView(_ nsView: NSScrollView, context: Context) {
        guard let tv = nsView.documentView as? NSTextView else { return }
        controller.textView = tv
        // Only push external changes (prefill / reset) in, never our own edits (avoid a loop).
        //
        // Judged against the text last synced either way, NOT against the storage (founder,
        // 2026-09-30): `applyEditorColors` recolours the storage, so it never equals the model's text,
        // and every update (any model change at all) reloaded it, which moves the caret to the end.
        var pushed = false
        if !context.coordinator.editing, !text.isEqual(to: context.coordinator.lastSynced) {
            context.coordinator.lastSynced = text
            tv.textStorage?.setAttributedString(text)
            Self.applyEditorColors(tv, palette: palette)   // re-color prefilled text (quote)
            pushed = true
        }
        // The quote's look is re-applied only when something it depends on changed: new text pushed
        // in, the palette (dark mode), or the fold (review, 2026-09-30: once per update it cost ~40 ms a
        // keystroke under a long quote). Reading `quoteFold?.folded` here is what makes SwiftUI call
        // this again when it changes.
        context.coordinator.palette = palette
        context.coordinator.fold = quoteFold
        _ = quoteFold?.folded
        // A light/dark switch with text already typed (GRE-533): the storage holds the old colour, so
        // re-colour it, then let the quote's look follow.
        let colorKey = NSColor(palette.text.color)
        if context.coordinator.editorColor != colorKey {
            context.coordinator.editorColor = colorKey
            if !pushed { Self.applyEditorColors(tv, palette: palette) }
        }
        context.coordinator.applyQuoteLook(to: tv, force: pushed)
    }

    @MainActor final class Coordinator: NSObject, NSTextViewDelegate {
        @Binding var text: NSAttributedString
        weak var textView: NSTextView?
        var photoSelection: PhotoSelection?
        var editing = false
        /// The text the editor and the model last agreed on: what was pushed in, or what an edit sent
        /// out. `updateNSView` reloads only when the model's text differs from it.
        var lastSynced = NSAttributedString()
        /// For re-applying the quote's look after an edit.
        var palette: Palette = .light
        /// The palette text colour the editor was last coloured for (GRE-533).
        var editorColor: NSColor?
        var fold: QuoteFold?
        var hider: QuoteGlyphHider?
        /// What the quote's look was last applied for, so it is re-applied only when one changes.
        private var appliedPalette: NSColor?
        private var appliedFolded: Bool?
        /// Whether the edit in progress reaches the quote (set in `shouldChangeTextIn`): an edit above
        /// it leaves the look as it was, since temporary attributes and paragraph styles move with the text.
        private var editTouchesQuote = true
        init(text: Binding<NSAttributedString>) { self._text = text }

        func applyQuoteLook(to tv: NSTextView, force: Bool) {
            let folded = fold?.folded ?? false
            let paletteKey = NSColor(palette.text.color)
            guard force || appliedPalette != paletteKey || appliedFolded != folded else { return }
            let folding = folded && appliedFolded == false
            appliedPalette = paletteKey; appliedFolded = folded
            QuoteDisplay.apply(to: tv, palette: palette, folded: folded)
            // Folding with the caret inside the quote would leave every keystroke refused (review M2).
            if folding, let storage = tv.textStorage {
                tv.setSelectedRange(QuoteDisplay.clampSelection(tv.selectedRange(), in: storage, folded: true))
            }
        }

        /// Which photo, if any, the selection is on (GRE-546): the formatting bar offers its size.
        func textViewDidChangeSelection(_ notification: Notification) {
            guard let tv = notification.object as? NSTextView else { return }
            photoSelection?.update(from: tv)
        }

        func textDidChange(_ notification: Notification) {
            guard let tv = notification.object as? NSTextView, let s = tv.textStorage else { return }
            let copy = NSAttributedString(attributedString: s)
            lastSynced = copy
            editing = true; text = copy; editing = false
            photoSelection?.update(from: tv)
            if editTouchesQuote { applyQuoteLook(to: tv, force: true) }
            editTouchesQuote = true
        }

        /// While folded, nothing may touch the hidden quote (app/compose-quote-design.md §2).
        func textView(_ tv: NSTextView, shouldChangeTextIn range: NSRange, replacementString: String?) -> Bool {
            guard let storage = tv.textStorage else { return true }
            let q = QuoteDisplay.quoteRange(in: storage)?.location
            editTouchesQuote = q.map { range.location + range.length >= $0 - 1 } ?? false
            let folded = fold?.folded ?? false
            if folded, !QuoteDisplay.allowsEdit(range, in: storage, folded: true),
               let undo = tv.undoManager, undo.isUndoing || undo.isRedoing {
                // Undo or Redo of a change inside the quote: show it and let it through (founder,
                // 2026-10-02). Refusing it did nothing and emptied the undo stack.
                fold?.folded = false
                applyQuoteLook(to: tv, force: true)
                return true
            }
            return QuoteDisplay.allowsEdit(range, in: storage, folded: folded)
        }

        /// While folded, typing at the end of the visible text never inherits the quote's mark (the
        /// character after the caret can be the hidden attribution's).
        func textView(_ tv: NSTextView, shouldChangeTypingAttributes old: [String: Any],
                      toAttributes new: [NSAttributedString.Key: Any]) -> [NSAttributedString.Key: Any] {
            guard fold?.folded == true, let storage = tv.textStorage, let limit = QuoteDisplay.visibleEnd(in: storage),
                  tv.selectedRange().location >= limit else { return new }
            var out = new; out[.fwQuote] = nil; return out
        }

        /// The caret never rests inside a quoted line's hidden "> " (app/compose-quote-design.md §1).
        func textView(_ tv: NSTextView, willChangeSelectionFromCharacterRange old: NSRange,
                      toCharacterRange new: NSRange) -> NSRange {
            guard let storage = tv.textStorage else { return new }
            let clamped = QuoteDisplay.clampSelection(new, in: storage, folded: fold?.folded ?? false)
            return QuoteDisplay.skipMarkers(clamped, from: old, in: storage)
        }

        /// Return-key interception for list paragraphs: EMPTY item + Return exits the list
        /// (de-lists this one paragraph, swallows the newline); non-empty item + Return continues
        /// it (inserts a fresh marker). A non-list paragraph falls through to the default
        /// newline. Mutating `tv.textStorage` here triggers `textDidChange` above exactly like
        /// any other edit, so the `editing`/`text` binding semantics are unchanged.
        func textView(_ tv: NSTextView, doCommandBy sel: Selector) -> Bool {
            if sel == #selector(NSResponder.insertNewline(_:)), let storage = tv.textStorage,
               let action = QuoteDisplay.continuation(at: tv.selectedRange().location, in: storage) {
                let raw: (String) -> Void = { text in
                    if let qtv = tv as? QuoteTextView { qtv.insertRaw(text) }
                    else { tv.insertText(text, replacementRange: tv.selectedRange()) }
                }
                // The line's own marker, every level of it, so a nested line keeps its level.
                let prefix = QuoteDisplay.linePrefix(at: tv.selectedRange().location, in: storage)
                switch action {
                case .continueQuote:
                    // A new quoted line, so the user's Return inside the quote stays in it.
                    raw("\n" + prefix)
                case .splitQuote:
                    // The quote splits around a new, unquoted line, where the caret goes (Gmail's way).
                    let at = tv.selectedRange().location
                    raw("\n\n" + prefix)
                    tv.setSelectedRange(NSRange(location: at + 1, length: 0))
                case .leaveQuote(let marker):
                    // An empty quoted line's marker goes: what is typed there is the user's own words.
                    if tv.shouldChangeText(in: marker, replacementString: "") {
                        storage.replaceCharacters(in: marker, with: "")
                        tv.didChangeText()
                    }
                }
                return true
            }
            if sel == #selector(NSResponder.deleteBackward(_:)), let storage = tv.textStorage,
               tv.selectedRange().length == 0,
               let marker = QuoteDisplay.markerBefore(caret: tv.selectedRange().location, in: storage) {
                // Backspace at a quoted line's start takes the line out of the quote (founder,
                // 2026-10-02); a second one joins it to the line above, as usual.
                if tv.shouldChangeText(in: marker, replacementString: "") {
                    storage.replaceCharacters(in: marker, with: "")
                    tv.didChangeText()
                }
                return true
            }
            guard sel == #selector(NSResponder.insertNewline(_:)), let storage = tv.textStorage else { return false }
            let ns = tv.string as NSString
            let caretLocation = tv.selectedRange().location
            let para = ns.paragraphRange(for: tv.selectedRange())
            guard para.length > 0,
                  let kind = storage.attribute(.fwListKind, at: para.location, effectiveRange: nil) as? String
            else { return false }   // not a list paragraph (or an empty document): default newline
            // `paragraphRange(for:)` INCLUDES the trailing "\n" terminator when the paragraph has
            // one (every paragraph except possibly the document's last), but markers/fwListKind/
            // fwListMarker never span that character — trim it before measuring "is this item
            // empty" or handing the range to the marker-strip helper, or both the emptiness check
            // and any deletion below would silently include one extra (non-list) character.
            let hasTerminator = ns.character(at: para.location + para.length - 1) == 0x0A
            let content = hasTerminator ? NSRange(location: para.location, length: para.length - 1) : para
            let markerLen = ListEditing.markerLength(in: content, storage: storage)
            let contentEmpty = content.length <= markerLen
            if contentEmpty {
                exitList(paragraph: content, storage: storage, textView: tv)
            } else {
                insertContinuationItem(at: caretLocation, paragraph: content, kind: kind, ns: ns, storage: storage, textView: tv)
            }
            return true
        }

        /// Empty list item + Return: de-list this one paragraph (strip fwListKind/marker/indent)
        /// and swallow the newline — no new paragraph is inserted.
        private func exitList(paragraph: NSRange, storage: NSTextStorage, textView tv: NSTextView) {
            storage.beginEditing()
            ListEditing.removeListFormatting(paragraph: paragraph, storage: storage)
            storage.endEditing()
            tv.didChangeText()

            let caret = min(paragraph.location, storage.length)
            tv.setSelectedRange(NSRange(location: caret, length: 0))

            // The paragraph text no longer carries fwListKind (removeListFormatting just
            // stripped it), but typingAttributes is a SEPARATE dict that does not auto-clear —
            // without resetting it here, the next character typed would still carry
            // fwListKind/fwListMarker and the serializer would treat the "exited" line as a list
            // item again.
            var typing = tv.typingAttributes
            typing.removeValue(forKey: .fwListKind)
            typing.removeValue(forKey: .fwListMarker)
            typing[.paragraphStyle] = NSParagraphStyle.default
            tv.typingAttributes = typing
        }

        /// Non-empty list item + Return: insert "\n" plus a fresh marker AT THE CARET and move the
        /// caret past the new marker. Inserting at the caret (rather than at the paragraph's end)
        /// makes both the common case and the mid-item case fall out correctly: at end-of-item it
        /// behaves as a plain append (nothing follows the caret to carry over); mid-item, the text
        /// AFTER the caret stays where it is — now following the newly-inserted "\n" + marker —
        /// so it becomes the new item's content, exactly like a normal paragraph split.
        private func insertContinuationItem(
            at caretLocation: Int, paragraph: NSRange, kind: String, ns: NSString, storage: NSTextStorage, textView tv: NSTextView
        ) {
            let style = (storage.attribute(.paragraphStyle, at: paragraph.location, effectiveRange: nil) as? NSParagraphStyle)
                ?? ListEditing.hangingIndentStyle()
            let baseFont = (storage.attribute(.font, at: paragraph.location, effectiveRange: nil) as? NSFont)
                ?? tv.font ?? .systemFont(ofSize: 13)
            let number = kind == "ol"
                ? ListEditing.contiguousOrderedCount(endingAt: paragraph, storage: storage, in: ns) + 1 : 0
            let marker = kind == "ol" ? "\(number).\t" : "\u{2022}\t"

            let insertion = NSMutableAttributedString(string: "\n", attributes: [.paragraphStyle: style, .font: baseFont])
            insertion.append(NSAttributedString(string: marker, attributes: [
                .fwListMarker: true,
                .fwListKind: kind,
                .paragraphStyle: style,
                .font: baseFont,
            ]))

            // Defensive clamp: the caret is guaranteed (by paragraphRange(for:) containing the
            // selection) to fall within this paragraph's content, but never insert outside it.
            let insertAt = min(max(caretLocation, paragraph.location), paragraph.location + paragraph.length)
            storage.beginEditing()
            storage.insert(insertion, at: insertAt)
            storage.endEditing()
            tv.didChangeText()

            let caret = min(insertAt + insertion.length, storage.length)
            tv.setSelectedRange(NSRange(location: caret, length: 0))

            var typing = tv.typingAttributes
            typing[.fwListKind] = kind
            typing[.paragraphStyle] = style
            typing[.font] = baseFont
            typing.removeValue(forKey: .fwListMarker)
            tv.typingAttributes = typing
        }
    }
}

/// Format toolbar for `RichTextEditor`: bold / italic / underline / link / bullet / numbered list.
/// Operates on the shared `RichTextEditingController` passed in — the caller must be the SAME
/// instance handed to the paired `RichTextEditor`.
struct RichTextFormatToolbar: View {
    @Environment(\.palette) private var palette
    let controller: RichTextEditingController

    @State private var showLinkPrompt = false
    @State private var linkURLText = ""

    var body: some View {
        // In a horizontal scroll view (founder, 2026-11-03: selecting a photo made the compose window
        // grow past its own edges): the bar's minimum width is then nothing, so however many controls
        // it shows, it can never widen the window; it scrolls instead when it runs out of room.
        ScrollView(.horizontal, showsIndicators: false) {
            controls
        }
        .background(palette.surface.color)
    }

    private var controls: some View {
        HStack(spacing: Space.s2) {
            formatButton("bold", "Bold") { controller.toggleBold() }
            formatButton("italic", "Italic") { controller.toggleItalic() }
            formatButton("underline", "Underline") { controller.toggleUnderline() }
            formatButton("strikethrough", "Strikethrough") { controller.textView?.toggleStrikethrough() }
            formatButton("link", "Link") { linkURLText = ""; showLinkPrompt = true }
            formatButton("list.bullet", "Bullet list") { controller.toggleList(ordered: false) }
            formatButton("list.number", "Numbered list") { controller.toggleList(ordered: true) }
            quoteButton
            Divider().frame(height: 16)
            formatButton("chevron.left.forwardslash.chevron.right", "Code") { controller.toggleCode() }
            textSizeMenu
            colorMenu
            alignmentMenu
            formatButton("eraser", "Clear Formatting") { controller.textView?.clearFormatting() }
            // Last, so the bar does not shift under the pointer when it appears.
            if let photo = controller.photoSelection.photo { imageSizeMenu(photo) }
        }
        .padding(.horizontal, Space.s3)
        .padding(.vertical, Space.s1)
        .popover(isPresented: $showLinkPrompt) {
            VStack(alignment: .leading, spacing: Space.s2) {
                Text("Link URL")
                    .font(DSFont.sans(FontSize.sm, weight: .medium))
                    .foregroundStyle(palette.text.color)
                TextField("https://example.com", text: $linkURLText)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 240)
                    .onSubmit { applyLink() }
                HStack {
                    Spacer()
                    Button("Cancel") { showLinkPrompt = false }
                    Button("Apply") { applyLink() }
                        .keyboardShortcut(.defaultAction)
                }
            }
            .padding(Space.s3)
        }
    }

    /// A menu rather than four buttons, because four more glyphs in a row this narrow is how a
    /// toolbar ends up in an overflow chevron (GRE-432's lesson, one level down).
    /// Font and size in one menu (GRE-548), so the row fits the window's 520 pt minimum.
    private var textSizeMenu: some View {
        Menu {
            Section("Font") {
                ForEach(FontFamily.allCases) { family in
                    Button(family.title) { controller.textView?.setFontFamily(family) }
                }
            }
            Section("Size") {
                ForEach(TextSize.allCases) { size in
                    Button { controller.setTextSize(size) } label: {
                        Text(size.title)
                    }
                }
            }
        } label: {
            Image(systemName: "textformat.size")
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Font and size")
    }

    /// The selected photo's size (founder, 2026-11-03): shown only while a photo is selected, and it
    /// changes only that photo. Sizes the photo cannot reach are off.
    private func imageSizeMenu(_ photo: InlinePhoto) -> some View {
        Menu {
            ForEach(PhotoSize.allCases) { size in
                Button { controller.resizePhotos(to: size) } label: {
                    if size == photo.size { Label(size.title, systemImage: "checkmark") } else { Text(size.title) }
                }
                .disabled(size != photo.size && !photo.canResize(to: size))
            }
        } label: {
            Image(systemName: "photo")
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.visible)
        .fixedSize()
        .help("Image Size: the selected photo's size")
        .accessibilityLabel("Image Size")
    }

    /// Text colour and highlight (GRE-548), Gmail's two palettes in one menu.
    private var colorMenu: some View {
        Menu {
            Section("Text Color") {
                Button("Default") { controller.textView?.setTextColor(nil) }
                ForEach(TextColor.allCases) { color in
                    Button(color.title) { controller.textView?.setTextColor(color) }
                }
            }
            Section("Highlight") {
                Button("None") { controller.textView?.setHighlight(nil) }
                ForEach(Highlight.allCases) { mark in
                    Button(mark.title) { controller.textView?.setHighlight(mark) }
                }
            }
        } label: {
            Image(systemName: "paintpalette")
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Text color and highlight")
    }

    /// Quote (GRE-551): the selected paragraphs as the user's own blockquote, or back out of it.
    private var quoteButton: some View {
        formatButton("text.quote", "Quote (\u{21E7}\u{2318}9)") { controller.textView?.toggleBlockQuote() }
            .keyboardShortcut("9", modifiers: [.command, .shift])
            .accessibilityLabel("Quote")
    }

    /// Alignment, then indent (GRE-548), the paragraph's two settings.
    private var alignmentMenu: some View {
        Menu {
            ForEach(TextAlignment.allCases) { alignment in
                Button { controller.setAlignment(alignment) } label: {
                    Label(alignment.title, systemImage: alignment.systemImage)
                }
            }
            Divider()
            Button { controller.textView?.indent(by: 1) } label: { Label("Indent", systemImage: "increase.indent") }
            Button { controller.textView?.indent(by: -1) } label: { Label("Outdent", systemImage: "decrease.indent") }
        } label: {
            Image(systemName: "text.alignleft")
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Alignment and indent")
    }

    private func applyLink() {
        controller.applyLink(urlString: linkURLText)
        showLinkPrompt = false
        linkURLText = ""
    }

    private func formatButton(_ icon: String, _ label: String, _ run: @escaping () -> Void) -> some View {
        Button(action: run) { Image(systemName: icon) }
            .buttonStyle(IconButtonStyle(palette: palette))
            .help(label)
            .foregroundStyle(palette.text.color)
    }
}
