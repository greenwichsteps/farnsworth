import SwiftUI

/// Throw a draft away from where you found it (GRE-476). Shown only on a draft row.
///
/// Mirrors `StarButton` deliberately: a plain button around one `FontSize.xs` glyph, so the call site
/// decides the surrounding spacing and the row's trailing edge stays measured geometry (see
/// `CollapsedMessageRow`).
///
/// The glyph is `FontSize.xs`, about 12pt, and the tappable area used to be exactly that — miss by two
/// points and nothing happened (founder, 2026-09-22). It now sits in a `hitSize` box, so the target is
/// square and forgiving while the glyph itself is unchanged. `CollapsedMessageRow.trashSlot` reserves
/// the same constant, which is what keeps the reservation matching the live control by construction
/// rather than by a number copied into two files.
///
/// The caption says Trash, not Delete, because it is recoverable: this runs Gmail's `messages.trash` on
/// the draft's message, which leaves the draft restorable from Trash. Probed against the live account
/// 2026-09-18.
struct DraftTrashButton: View {
    let color: Color
    let direction: TrashAction
    let action: () -> Void

    /// The tappable square around the glyph. 22 rather than Apple's 44 minimum because this sits
    /// INSIDE a conversation row next to the star, and a 44pt target would push the snippet a third
    /// of an inch clear of the edge; 22 roughly doubles the old area without moving the layout much.
    static let hitSize: CGFloat = 22

    var body: some View {
        Button(action: action) {
            Image(systemName: Self.icon(direction))
                .font(DSFont.sans(FontSize.xs))
                .foregroundStyle(color)
                .frame(width: Self.hitSize, height: Self.hitSize)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(Self.caption(direction))
        .accessibilityLabel(Self.caption(direction))
    }

    /// One caption per direction, used by the button, both context menus and the open message's ⋯ menu.
    /// GRE-440's lesson: the same action drifted into three captions across three surfaces before
    /// `MailboxActionAvailability` became the single answer.
    ///
    /// Draft-specific wording rather than `TrashAction.label`, because these controls sit on one message
    /// inside a conversation and "Move Back" alone would not say what is being moved back. The DIRECTION
    /// still comes from the shared pair, so the two can never disagree about which way they go.
    static func caption(_ direction: TrashAction) -> String {
        switch direction {
        case .trash: "Move Draft to Trash"
        case .putBack: "Move Draft Back"
        }
    }

    static func icon(_ direction: TrashAction) -> String {
        switch direction {
        case .trash: "trash"
        case .putBack: "arrow.uturn.backward"
        }
    }
}
