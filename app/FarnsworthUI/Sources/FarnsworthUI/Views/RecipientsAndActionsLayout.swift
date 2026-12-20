import SwiftUI

/// The header's recipient lines and the message's buttons (GRE-567; narrow pane, founder 2026-12-05).
///
/// Its subviews are flat: the buttons (`Role.actions`), then each recipient line's label (`Role.label`)
/// followed by that line's people and its "+N more" (`Role.item`). Two arrangements:
///
/// - **Beside**, when every person fits WHOLE in the room left beside the buttons: each label with its
///   people wrapping after it, the buttons at the top right. A wide pane looks as it always has.
/// - **Under**, when any person would be cut off there: the first label shares a line with the buttons
///   and the people wrap underneath across the whole width, as another Mac mail app does. Further labels get a
///   line of their own above their people. Each line of people starts flush with the label, the
///   token's hover inset hanging outside, so the text lines up (founder, 2026-12-05).
///
/// Before this, the people always got only the width left of the buttons, so in a narrow pane every
/// address was cut to "someone@g…" (founder's screenshot beside another Mac mail app, 2026-12-05).
struct RecipientsAndActionsLayout: Layout {
    enum Role: Equatable { case actions, label, item(inset: CGFloat) }
    struct RoleKey: LayoutValueKey { static let defaultValue: Role = .item(inset: 0) }

    var spacing: CGFloat = Space.s2
    var labelGap: CGFloat = Space.s1
    var itemSpacing: CGFloat = Space.s1
    var lineSpacing: CGFloat = Space.s1
    var groupSpacing: CGFloat = 2

    struct Piece: Equatable { var role: Role; var size: CGSize }
    struct Arrangement: Equatable { var frames: [CGRect]; var height: CGFloat; var under: Bool }

    /// Where everything goes at `width`, from each piece's ideal size. Pure, so the arrangement is tested
    /// without rendering. A piece wider than the whole width is capped to it (it truncates).
    func arrange(_ pieces: [Piece], width: CGFloat) -> Arrangement {
        var frames = [CGRect](repeating: .zero, count: pieces.count)
        let actionsIndex = pieces.firstIndex { $0.role == .actions }
        let actions = actionsIndex.map { pieces[$0].size } ?? .zero
        let besideActions = actionsIndex == nil ? width : width - actions.width - spacing

        // Each label with the indices of its people.
        var groups: [(label: Int, items: [Int])] = []
        for (index, piece) in pieces.enumerated() {
            switch piece.role {
            case .actions: continue
            case .label: groups.append((index, []))
            case .item: if !groups.isEmpty { groups[groups.count - 1].items.append(index) }
            }
        }
        groups.removeAll { $0.items.isEmpty }

        let under = groups.contains { group in
            let room = besideActions - pieces[group.label].size.width - labelGap
            return group.items.contains { pieces[$0].size.width > room }
        }

        /// Wraps `items` from `x0` within `maxX`, starting at `y`; returns the bottom.
        func flow(_ items: [Int], x0: CGFloat, maxX: CGFloat, y: CGFloat, hangInset: Bool) -> CGFloat {
            var lineStart = true, x = x0, lineY = y, lineHeight: CGFloat = 0
            var bottom = y
            for index in items {
                var size = pieces[index].size
                size.width = min(size.width, maxX - x0)
                let inset: CGFloat = { if hangInset, case .item(let i) = pieces[index].role { return i }; return 0 }()
                if !lineStart && x + itemSpacing + size.width > maxX {
                    lineY += lineHeight + lineSpacing
                    lineStart = true; lineHeight = 0
                }
                let left = lineStart ? x0 - inset : x + itemSpacing
                frames[index] = CGRect(origin: CGPoint(x: left, y: lineY), size: size)
                x = left + size.width
                lineHeight = max(lineHeight, size.height)
                lineStart = false
                bottom = lineY + lineHeight
            }
            return bottom
        }

        var y: CGFloat = 0
        if under {
            for (n, group) in groups.enumerated() {
                let label = pieces[group.label].size
                let row = n == 0 ? max(label.height, actions.height) : label.height
                frames[group.label] = CGRect(origin: CGPoint(x: 0, y: y + (row - label.height) / 2), size: label)
                y = flow(group.items, x0: 0, maxX: width, y: y + row + lineSpacing, hangInset: true) + groupSpacing
            }
            y -= groupSpacing
        } else {
            for group in groups {
                let label = pieces[group.label].size
                let x0 = label.width + labelGap
                let firstLine = group.items.map { pieces[$0].size.height }.max() ?? label.height
                frames[group.label] = CGRect(origin: CGPoint(x: 0, y: y + max(0, firstLine - label.height) / 2),
                                             size: label)
                y = max(flow(group.items, x0: x0, maxX: besideActions, y: y, hangInset: false),
                        y + label.height) + groupSpacing
            }
            if !groups.isEmpty { y -= groupSpacing }
            y = max(y, actions.height)
        }
        if let actionsIndex {
            frames[actionsIndex] = CGRect(origin: CGPoint(x: width - actions.width, y: 0), size: actions)
            y = max(y, actions.height)
        }
        return Arrangement(frames: frames, height: y, under: under)
    }

    private func pieces(_ subviews: Subviews) -> [Piece] {
        subviews.map { Piece(role: $0[RoleKey.self], size: $0.sizeThatFits(.unspecified)) }
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let all = pieces(subviews)
        let width = proposal.width ?? all.reduce(0) { $0 + $1.size.width + spacing }
        return CGSize(width: width, height: arrange(all, width: width).height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let arranged = arrange(pieces(subviews), width: bounds.width)
        for (subview, frame) in zip(subviews, arranged.frames) {
            subview.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                          anchor: .topLeading, proposal: ProposedViewSize(frame.size))
        }
    }
}

extension View {
    /// What this view is to `RecipientsAndActionsLayout`.
    func recipientRole(_ role: RecipientsAndActionsLayout.Role) -> some View {
        layoutValue(key: RecipientsAndActionsLayout.RoleKey.self, value: role)
    }
}
