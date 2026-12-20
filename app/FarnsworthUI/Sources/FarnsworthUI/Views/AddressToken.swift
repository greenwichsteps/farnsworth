import AppKit
import SwiftUI

/// A person in a message header: the sender, or one recipient (GRE-480, GRE-483).
///
/// Another Mac mail app's shape, which the founder asked for by screenshot. Hovering fills a rounded box and
/// reveals a chevron, which does two jobs: it advertises that the name is a control at all, and on a
/// line of several recipients it shows exactly WHICH one is about to be acted on. That second job is
/// the reason the recipients got tokens too.
///
/// Both clicks open the same menu. Left-click goes through the `Menu`; right-click through the
/// `.contextMenu`. The founder's note was that a control you can only LEFT-click is backwards, since
/// right-click is what a menu usually implies.
///
/// The chevron's width is reserved whether or not it is showing. Revealing it on hover would change the
/// token's width, and these sit inside a `FlowLayout`, so the line would re-wrap under the pointer.
struct AddressToken: View {
    /// The hover pill's padding beside the text. A token that must line up with plain text beside it
    /// (the sender's name over "To:") hangs this much outside its column.
    static let hoverInset: CGFloat = Space.s1
    @Environment(\.palette) private var palette
    let person: Person
    /// The sender shows `Name <address>`; a recipient shows the name alone, with its address in the
    /// menu and the tooltip. A To line of ten full addresses is unreadable.
    let showsAddress: Bool
    /// The sender's address on a line of its own under the name, for a pane too narrow to hold both
    /// (`MessageView.senderLine`). The address must always be readable: it is what a forged name is
    /// checked against (review 2026-12-18, 7 #3).
    var addressBelow = false
    let onNewMessage: (String) -> Void
    let onSearch: (String) -> Void
    /// Block or Unblock this person (GRE-577). Passed for the SENDER only; nil leaves the entry out.
    var block: BlockSenderAction? = nil
    var onBlock: (BlockSenderAction) -> Void = { _ in }
    /// A recipient followed by another (or by "+N more") ends with a comma (founder, 2026-12-07).
    var trailingComma = false
    @State private var hovering = false

    var body: some View {
        if person.address.isEmpty {
            // Nothing to copy, compose to or search for, so no control: plain text rather than a menu
            // of actions that cannot work.
            label(showingChevron: false)
        } else {
            Menu {
                items
            } label: {
                label(showingChevron: true)
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            // Vertical only. A bare `.fixedSize()` refuses to compress HORIZONTALLY, so at narrow pane
            // widths the header demanded its ideal width and the whole reading pane's layout blew out
            // past its column (founder screenshot, 2026-09-18). The name and address handle overflow
            // themselves, by line limit and truncation.
            .fixedSize(horizontal: false, vertical: true)
            .onHover { hovering = $0 }
            .contextMenu { items }
            .help(SenderIdentity.tooltip(name: person.name, address: person.address))
            .accessibilityLabel(SenderIdentity.tooltip(name: person.name, address: person.address))
        }
    }

    /// One list, used by both the left-click menu and the right-click menu, so the two can never drift
    /// apart the way three copies of one action did before GRE-440.
    @ViewBuilder private var items: some View {
        Button("Copy Address") { copy(SenderIdentity.address(name: person.name, address: person.address)) }
        Button("Copy Name and Address") {
            copy(SenderIdentity.nameAndAddress(name: person.name, address: person.address))
        }
        Divider()
        Button("New Message") { onNewMessage(person.address) }
        Button("Search for \"\(person.address)\"") { onSearch(person.address) }
        if let block {
            Divider()
            Button(block.title) { onBlock(block) }
        }
    }

    /// What the token calls the person. Only the sender has an address beside the name to hold a forged
    /// one against, so only the sender's name can give way to it.
    private var shownName: String? {
        showsAddress ? SenderIdentity.headerName(name: person.name, address: person.address)
            : SenderIdentity.withoutReordering(person.name)
    }

    private var shownAddress: String { SenderIdentity.withoutReordering(person.address) }

    private func label(showingChevron: Bool) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            nameLine(showingChevron: showingChevron)
            if addressBelow, shownName != nil {
                // Up to four lines, cut in the MIDDLE past that: an address can be made endless, and its
                // two ends are what tell it apart.
                addressText("<\(shownAddress)>")
                    .lineLimit(4)
                    .truncationMode(.middle)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, Self.hoverInset)
        .padding(.vertical, 1)
        .background(RoundedRectangle(cornerRadius: Radius.sm)
            .fill(hovering ? Color(nsColor: .selectedContentBackgroundColor) : .clear))
        .animation(.easeOut(duration: 0.12), value: hovering)
        .contentShape(RoundedRectangle(cornerRadius: Radius.sm))
    }

    private func addressText(_ text: String) -> some View {
        Text(text)
            .font(DSFont.sans(FontSize.sm))
            .foregroundStyle(hovering ? palette.onSelection.color : palette.textMuted.color)
    }

    private func nameLine(showingChevron: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Space.s1) {
            Text(shownName ?? shownAddress)
                // One size for everyone in the header, sender and recipients alike, and the same
                // size as the message body. Only the WEIGHT distinguishes the sender (founder,
                // 2026-09-22); a recipient at `sm` made the To line read as a caption.
                .font(DSFont.sans(FontSize.sm, weight: showsAddress ? .semibold : .regular))
                .foregroundStyle(Self.foreground(hovering: hovering, isSender: showsAddress,
                                                 palette: palette).color)
                // An address standing in for the name is never cut short; a name may be.
                .lineLimit(shownName == nil && addressBelow ? 4 : 1)
                .truncationMode(shownName == nil ? .middle : .tail)
                .clipped()   // marks stacked under a letter would draw over the address below
            if showsAddress {
                if !addressBelow, shownName != nil {
                    addressText("<\(shownAddress)>").lineLimit(1)
                }
                if showingChevron {
                    chevron.opacity(hovering ? 1 : 0)   // reserved, not inserted: see the type's doc
                }
            } else {
                // A recipient's comma and chevron share one slot right after the name: the comma at
                // rest, the chevron on hover. The slot keeps its width either way, so nothing re-wraps,
                // and the comma hugs the name instead of trailing the chevron's reserved room
                // (founder, 2026-12-07, after another Mac mail app's comma-separated recipients).
                ZStack(alignment: .leading) {
                    if trailingComma {
                        Text(",")
                            .font(DSFont.sans(FontSize.sm))
                            .foregroundStyle(palette.textMuted.color)
                            .opacity(hovering ? 0 : 1)
                    }
                    if showingChevron {
                        // It draws 3 pt into the hover padding, which is empty pill when it shows, so
                        // the slot (and the space after every comma) is that much narrower.
                        chevron.padding(.leading, 1).padding(.trailing, -3).opacity(hovering ? 1 : 0)
                    }
                }
                .padding(.leading, -Space.s1)   // undo the HStack's spacing: the comma touches the name
            }
        }
    }

    private var chevron: some View {
        Image(systemName: "chevron.down")
            .font(DSFont.sans(FontSize.xs))
            .imageScale(.small)
            .foregroundStyle(hovering ? palette.onSelection.color : palette.textMuted.color)
    }

    /// The token's text colour.
    ///
    /// Hovering fills the box with the macOS selection blue, the SAME colour `MailListView` paints a
    /// selected row with, so the app has one highlight rather than two that nearly match. The text on it
    /// must therefore be `onSelection`, never `onAccent`: that token is near-black in dark mode and
    /// pairs with the Farnsworth accent surface, not with this blue. Using it here would reproduce
    /// GRE-396, where a selected row rendered near-black on blue.
    static func foreground(hovering: Bool, isSender: Bool, palette: Palette) -> DSColor {
        if hovering { return palette.onSelection }
        return isSender ? palette.text : palette.textMuted
    }

    private func copy(_ s: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(s, forType: .string)
    }
}
