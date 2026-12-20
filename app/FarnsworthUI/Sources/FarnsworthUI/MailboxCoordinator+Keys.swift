import Foundation

extension MailboxCoordinator {
    /// What a Gmail-preset key does here and now, or nil when it would do nothing (GRE-404).
    ///
    /// The availability and the call come out of ONE switch, from ONE `MailboxActionAvailability` read,
    /// so a key can never act where its menu item is disabled, and the direction of a pair (Put Back in
    /// the Trash, Not Spam in Spam) is captured once, as the menu captures it. Modality is the gate's
    /// job (`KeyRouterGate`), not this one's. `next`, `previous` and `undo` are window-level and
    /// belong to `MailboxKeyRouter`, so they are nil here.
    func keyCommand(_ action: KeyAction) -> (@MainActor () async -> Void)? {
        let a = MailboxActionAvailability(self)
        switch action {
        case .compose:
            guard let account = newMessageDefaultAccount else { return nil }
            return { self.compose(.new(to: "", accountId: account)) }
        case .reply, .replyAll, .forward:
            guard a.canReply, let id = a.newestMessageID, let account = a.newestMessageAccountId else { return nil }
            let intent: ComposeModel.Intent = switch action {
            case .reply: .reply(parentID: id, accountId: account)
            case .replyAll: .replyAll(parentID: id, accountId: account)
            default: .forward(parentID: id, accountId: account)
            }
            return { self.compose(intent) }
        case .archive:
            guard a.canTriage, a.canArchive else { return nil }
            return { await self.archiveSelection() }
        case .trash:
            guard a.canTriage else { return nil }
            let bin = a.trashAction
            return { await self.perform(bin) }
        case .spam:
            guard a.canTriage else { return nil }
            let spam = a.spamAction
            return { await self.perform(spam) }
        case .toggleStar:
            guard a.canTriage else { return nil }
            let star = a.starAction
            return { await self.perform(star) }
        case .markRead, .markUnread:
            guard a.canTriage else { return nil }
            let read = action == .markRead
            return { await self.markSelection(read: read) }
        case .markImportant, .markNotImportant:
            guard a.canTriage else { return nil }
            let targets = orderedSelection, on = action == .markImportant
            return { await self.setImportant(targets, on) }
        case .moveTo:
            guard a.canMoveTo else { return nil }
            return { self.requestMoveTo() }
        case .search:
            return { self.requestSearchFocus() }
        case .backToList:
            return { self.requestListFocus() }
        case .showShortcuts:
            return { self.requestShortcutsWindow() }
        case .expandAll, .collapseAll:
            guard canExpandAllConversations else { return nil }
            let expand = action == .expandAll
            return { self.reading.setAllExpanded(expand) }
        case .next, .previous, .undo:
            return nil
        }
    }

    /// `j`/`k` when the router has no list table to send an arrow key to: select and open the row
    /// `step` away from the selection (from its last row going down, its first going up), clamped at
    /// both ends. Nothing selected: the first row. Returns whether the selection moved. It does not
    /// scroll; the router prefers the table's own arrow handling, which does.
    func selectAdjacent(_ step: Int) async -> Bool {
        let ids = list.rows.map(\.id)
        guard !ids.isEmpty else { return false }
        let ordered = orderedSelection
        guard let anchor = step > 0 ? ordered.last : ordered.first,
              let index = ids.firstIndex(of: anchor) else {
            await select(ids[0])
            return true
        }
        let next = min(max(index + step, 0), ids.count - 1)
        guard next != index else { return false }
        await select(ids[next])
        return true
    }
}
