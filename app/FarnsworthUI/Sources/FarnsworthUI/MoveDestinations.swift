import Foundation
/// One entry in the "Move to" control (GRE-388, GRE-392, GRE-390).
///
/// The toolbar and the menu bar present this list differently, because only one of them can host a
/// filter field: the toolbar is a popover, the menu bar has to stay an `NSMenu`. What they must NOT do
/// is each decide for themselves WHAT is in the list. They already had: the toolbar offered Report
/// Spam and the menu bar did not, and neither excluded the label you were looking at. That is the
/// shape `MailboxActionAvailability` was introduced to end, applied to a list instead of a caption.
struct MoveDestination: Identifiable, Equatable {
    enum Action: Equatable {
        case label(UserLabel)
        case inbox
        case trash
        case spam(SpamAction)
    }
    let name: String
    let icon: String
    let action: Action

    var id: String {
        switch action {
        case .label(let label): "label:\(label.id)"
        case .inbox: "inbox"
        case .trash: "trash"
        case .spam: "spam"
        }
    }
}

enum MoveDestinations {
    /// Where a move can go from the mailbox being viewed.
    ///
    /// The label you are LOOKING AT is never offered, which follows from what "move" now means rather
    /// than being a separate rule: `MailboxCoordinator.moveTo` strips the current view's label, so
    /// "move Mercury to Mercury" would remove and re-add one label and leave the user where they
    /// started (founder decision, 2026-09-21).
    static func sections(labels: [UserLabel],
                         viewing: SidebarItem?,
                         canMoveToInbox: Bool,
                         spam: SpamAction) -> (labels: [MoveDestination], mailboxes: [MoveDestination]) {
        let current = currentLabelID(viewing)
        let labelItems = applicable(labels, viewing: viewing)
            .filter { $0.labelID != current }
            .map { MoveDestination(name: $0.displayName, icon: "tag", action: .label($0)) }

        var mailboxes: [MoveDestination] = []
        if canMoveToInbox {
            mailboxes.append(MoveDestination(name: "Inbox", icon: "tray", action: .inbox))
        }
        // "Trash", not `TrashAction`'s "Move to Trash". These entries are DESTINATIONS inside a
        // control already called "Move to", so they take nouns; the shared caption is for the
        // surfaces where the same thing is an ACTION (the toolbar button, the Message menu, the row
        // context menu), and those still read it from `TrashAction` so they cannot drift. The icon
        // does come from there, because the glyph means the same thing in both framings.
        mailboxes.append(MoveDestination(name: "Trash", icon: TrashAction.trash.label.icon,
                                         action: .trash))
        mailboxes.append(MoveDestination(name: spam.label.title, icon: spam.label.icon,
                                         action: .spam(spam)))
        return (labelItems, mailboxes)
    }

    /// The user labels worth offering to APPLY from the mailbox being viewed, for "Move to" and for the
    /// Label menus alike.
    ///
    /// Inside a user label's mailbox every row is that label's account's mail (the list is narrowed to
    /// it), and a message can only carry its own account's labels, so another account's labels are
    /// hidden rather than offered and refused. Anywhere else, with more than one account in scope, the
    /// selection can be either account's mail, so every label is offered and the coordinator refuses a
    /// cross-account one (`MailboxCoordinator.applyLabel(_:label:)`).
    static func applicable(_ labels: [UserLabel], viewing: SidebarItem?) -> [UserLabel] {
        guard case .userLabel(let current) = viewing else { return labels }
        return labels.filter { $0.account == current.account }
    }

    /// The label whose mailbox is on screen, or nil when the view is not a user label.
    ///
    /// Only a USER label counts. A system mailbox is either one the menu is hidden in (Trash, Spam,
    /// Sent) or one where "remove the current label" is already covered: the Inbox by `moveTo`'s own
    /// INBOX removal, All Mail and a category by there being no label to strip.
    static func currentLabelID(_ item: SidebarItem?) -> String? {
        if case .userLabel(let label) = item { return label.labelID }
        return nil
    }

    /// GRE-390's filter. Case- and diacritic-insensitive substring, not a prefix: a user who types
    /// "work" should find "Client Work", which is the case that makes the field worth having.
    static func matching(_ destinations: [MoveDestination], query: String) -> [MoveDestination] {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return destinations }
        return destinations.filter {
            $0.name.range(of: q, options: [.caseInsensitive, .diacriticInsensitive]) != nil
        }
    }

    /// Carry out a destination. One place, because the two surfaces offering this list must not each
    /// decide what an entry DOES: the toolbar and the menu bar already disagreed about what was in
    /// the list, which is the same failure one level up.
    /// Carry out a destination over the SELECTION (GRE-194).
    ///
    /// The single-target twin this replaced is DELETED rather than kept. Its own doc said "one place,
    /// because the two surfaces offering this list must not each decide what an entry DOES" — and two
    /// overloads whose `.inbox` arms had drifted apart is that failure with extra steps (review M4).
    /// Nothing calls a destination on one row any more: the toolbar popover and the menu bar both act
    /// on the selection, which is one row in the ordinary case.
    ///
    /// It exists because the alternative was a dead menu. "Move to" is offered whenever triage is, so
    /// a multi-selection showed the list and every entry silently did nothing, the target-less action
    /// having returned early. That is the ⇧⌘J-inside-a-closed-Menu defect again (GRE-183), and a menu
    /// that claims an action it cannot perform is worse than one that withholds it.
    @MainActor
    static func run(_ destination: MoveDestination, onSelectionOf coordinator: MailboxCoordinator) async {
        await run(destination, on: coordinator.orderedSelection, coordinator: coordinator)
    }

    /// The one dispatch, over named targets (GRE-523). The selection form above is this with the
    /// selection passed in, so the list's right-click menu, which names the row under the pointer when
    /// it lies outside the selection, cannot route an entry differently from the toolbar.
    @MainActor
    static func run(_ destination: MoveDestination, on targets: [MailTarget],
                    coordinator: MailboxCoordinator) async {
        switch destination.action {
        case .label(let label): await coordinator.move(targets, to: label)
        case .inbox: await coordinator.moveToInbox(targets)
        case .trash: await coordinator.trash(targets)
        case .spam(let action): await coordinator.perform(action, on: targets)
        }
    }
}
