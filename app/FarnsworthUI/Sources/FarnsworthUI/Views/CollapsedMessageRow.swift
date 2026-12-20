import SwiftUI

/// A closed message (GRE-447 spec §9.2): avatar, name and date, then a one-line snippet with the Sent
/// chip and star. The row is one button that opens the message; the star is laid over it rather than
/// inside it, so starring never also opens the message.
///
/// Dates share one right edge with the open message (founder live-verify, 2026-09-14), so the button
/// spans the full width and line 2 ends in an empty slot the size of the star. The real star is an
/// overlay over that slot, at the row's trailing edge and centred on the snippet's text.
struct CollapsedMessageRow: View {
    @Environment(\.palette) private var palette
    let message: ReadingMessage
    let onOpen: () -> Void
    let onToggleStar: () async -> Void
    /// The per-message menu (GRE-476), shared with the open message so the two cannot drift.
    let menu: MessageMenuActions

    private var onTrashDraft: (() -> Void)? { menu.onTrashDraft }

    var body: some View {
        Button(action: onOpen) {
            HStack(alignment: .top, spacing: Space.s3) {
                SenderAvatar(name: message.sender, address: message.senderAddress)
                VStack(alignment: .leading, spacing: Space.s1) {
                    // GRE-450: the full timestamp first, the numeric date when the pane is too narrow.
                    // The open message's header does the same, so a conversation's rows shorten together.
                    ViewThatFits(in: .horizontal) {
                        senderLine(date: message.date)
                        senderLine(date: message.dateCompact)
                    }
                    // A draft never expands (it reopens compose, GRE-468), so this row is the only place
                    // its recipients can show (GRE-544): one muted line, as the open header has To/Cc.
                    if message.isDraft, let recipients = draftRecipients {
                        Text(recipients)
                            .font(DSFont.sans(FontSize.sm))
                            .foregroundStyle(palette.textMuted.color)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    HStack(alignment: .firstTextBaseline, spacing: Space.s2) {
                        Text(message.snippet)
                            .font(DSFont.sans(FontSize.sm))
                            .foregroundStyle((message.isUnread ? palette.text : palette.textMuted).color)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .alignmentGuide(.collapsedRowSnippet) { $0[VerticalAlignment.center] }
                        Spacer(minLength: Space.s2)
                        // Mirrors the open message's actions line: the chip, then the star's place.
                        HStack(spacing: 0) {
                            if message.isDraft { DraftChip().padding(.trailing, Space.s1) }
                            else if message.isSent { SentChip().padding(.trailing, Space.s1) }
                            if onTrashDraft != nil { trashSlot }
                            starSlot
                        }
                    }
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        // The full per-message menu (GRE-476 item 2), which subsumes the draft-only menu item 1 put
        // here. Safe to wrap the whole row: a collapsed row has no web view to take the right-click
        // from, which is why the open message attaches this to its header instead.
        .modifier(MessageContextMenu(message: message, actions: menu))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityText)
        .accessibilityAddTraits(.isButton)
        // Outside the button and after its accessibility element, so the star is its own control: it
        // takes the click in its slot, and VoiceOver reaches it separately.
        .overlay(alignment: Alignment(horizontal: .trailing, vertical: .collapsedRowSnippet)) {
            // Both controls share ONE offset, so adding the trash cannot move the star: the HStack's
            // trailing edge is where the star's padded box used to be, and the trash simply occupies
            // `trashSlot`'s reserved width to its left.
            HStack(spacing: 0) {
                if let onTrashDraft {
                    DraftTrashButton(color: palette.textMuted.color,
                                     direction: message.isInTrash ? .putBack : .trash,
                                     action: onTrashDraft)
                        .padding(.horizontal, Space.s2).padding(.vertical, Space.s1)
                }
                StarButton(isStarred: message.isStarred, starredColor: palette.accent.color,
                           emptyColor: palette.textMuted.color, action: onToggleStar)
                    // The same width as the open message's star hit area, but shorter: the row's line
                    // spacing is Space.s1, so the target stops at the boundary with line 1's date above
                    // it instead of reaching a few points into it.
                    .padding(.horizontal, Space.s2).padding(.vertical, Space.s1)
            }
            // Its padding would put the glyph 8pt inside the edge; this moves it to the ⋯ inset.
            .offset(x: Space.s2 - Self.trailingGlyphInset)
        }
        .padding(.vertical, Space.s3)
    }

    /// The sender and the timestamp on one line, at a given form of the date (GRE-450). See
    /// `MessageView.senderLine` for why the candidates are measured this way.
    private func senderLine(date: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Space.s2) {
            if message.isUnread {
                Circle().fill(palette.accent.color).frame(width: 7, height: 7)
            }
            Text(message.sender)
                // The same size as the OPEN message's header and as the body (founder, 2026-09-23). A collapsed
                // row is the same header one line high; at 16 against a 14 header the thread read as
                // though the unopened messages mattered more than the one being read.
                .font(DSFont.sans(FontSize.sm, weight: .semibold))
                .foregroundStyle(palette.text.color)
                .lineLimit(1)
            Spacer(minLength: Space.s2)
            Text(date)
                .font(DSFont.sans(FontSize.sm))
                .foregroundStyle(palette.textMuted.color)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)   // the name gives, not the date
        }
    }

    /// How far inside the trailing edge the open message's ⋯ menu draws its glyph, measured from a hosted
    /// render on macOS 26 (2026-09-14). The collapsed star's glyph sits the same distance in, so the two
    /// line up without the open message moving. The overlay takes no part in layout, so its hit area
    /// simply reaches 5pt into the pane's padding.
    private static let trailingGlyphInset: CGFloat = 3

    /// Reserves the trash's place immediately before the star's, so the snippet and the Draft chip stop
    /// short of it. Built from the same glyph, font, HIT SIZE and horizontal padding as the live
    /// button, so the reservation matches the overlay by construction rather than by a measured
    /// constant. `DraftTrashButton.hitSize` is shared for exactly that reason: it grew on 2026-09-22
    /// to make the target forgiving, and a copy here would have silently stopped matching.
    private var trashSlot: some View {
        Image(systemName: DraftTrashButton.icon(message.isInTrash ? .putBack : .trash))
            .font(DSFont.sans(FontSize.xs))
            .frame(width: DraftTrashButton.hitSize, height: DraftTrashButton.hitSize)
            .padding(.horizontal, Space.s2)
            .hidden()
    }

    /// Reserves the star's place at the end of line 2, so the snippet truncates and the Sent chip stops
    /// before it: the same glyph and font as the overlaid star, its full padding on the leading side and
    /// only `trailingGlyphInset` on the trailing side. The gap from the chip to the star then matches the
    /// open message's, and the star's hit area starts exactly where this slot does.
    private var starSlot: some View {
        Image(systemName: message.isStarred ? "star.fill" : "star")
            .font(DSFont.sans(FontSize.xs))
            .padding(.leading, Space.s2)
            .padding(.trailing, Self.trailingGlyphInset)
            .hidden()
    }

    /// "Unread, Jane Doe, Draft, Sep 7, 2026 at 11:51 AM, snippet". The unread dot and BOTH chips, Draft
    /// (GRE-468) and Sent, are inside the combined element, so VoiceOver hears them only through this
    /// label. A row carries at most one of the two in practice, but nothing here assumes that: the
    /// chips are read in the order they are drawn. Empty parts (no date, no snippet) are skipped rather
    /// than read as a stray comma.
    private var draftRecipients: String? { Self.draftRecipients(to: message.to, cc: message.cc) }

    /// "To: Jonah Example, ops@x.com · Cc: …": each person by name, or by address when there is no name;
    /// nil when the draft has no recipients yet.
    static func draftRecipients(to: [Person], cc: [Person]) -> String? {
        func names(_ people: [Person]) -> String { people.map { $0.name.isEmpty ? $0.address : $0.name }.joined(separator: ", ") }
        let parts = [("To", to), ("Cc", cc)].filter { !$0.1.isEmpty }.map { "\($0.0): \(names($0.1))" }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private var accessibilityText: String {
        var parts: [String] = []
        if message.isUnread { parts.append("Unread") }
        parts.append(message.sender)
        if message.isDraft { parts.append("Draft") }
        if message.isDraft, let recipients = draftRecipients { parts.append(recipients) }
        if message.isSent { parts.append("Sent") }
        parts += [message.date, message.snippet]
        return parts.filter { !$0.isEmpty }.joined(separator: ", ")
    }
}

private extension VerticalAlignment {
    /// The centre of a collapsed row's snippet line, for placing the star on it from outside the button.
    enum CollapsedRowSnippet: AlignmentID {
        static func defaultValue(in d: ViewDimensions) -> CGFloat { d[VerticalAlignment.center] }
    }
    static let collapsedRowSnippet = VerticalAlignment(CollapsedRowSnippet.self)
}
