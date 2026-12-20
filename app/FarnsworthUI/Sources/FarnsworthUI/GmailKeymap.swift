import AppKit

/// What a single key asks for in the Gmail preset (GRE-404). Coordinator-level actions are turned into
/// calls by `MailboxCoordinator.keyCommand(_:)`; `next`, `previous` and `undo` are window-level and
/// handled by `MailboxKeyRouter`.
enum KeyAction: String, CaseIterable, Sendable {
    case compose, reply, replyAll, forward
    case archive, trash, spam, toggleStar, markRead, markUnread, markImportant, markNotImportant, moveTo
    case search, next, previous, backToList, expandAll, collapseAll, undo, showShortcuts

    var title: String {
        switch self {
        case .compose: "New message"
        case .reply: "Reply"
        case .replyAll: "Reply all"
        case .forward: "Forward"
        case .archive: "Archive"
        case .trash: "Move to Trash"
        case .spam: "Report spam"
        case .toggleStar: "Star or unstar"
        case .markRead: "Mark as read"
        case .markUnread: "Mark as unread"
        case .markImportant: "Mark as important"
        case .markNotImportant: "Mark as not important"
        case .moveTo: "Move to…"
        case .search: "Search mail"
        case .next: "Next (older) message"
        case .previous: "Previous (newer) message"
        case .backToList: "Back to the message list"
        case .expandAll: "Expand all messages"
        case .collapseAll: "Collapse all messages"
        case .undo: "Undo"
        case .showShortcuts: "Show keyboard shortcuts"
        }
    }

    /// Only navigation acts on key repeat: holding `e` must archive one conversation, not twenty.
    var repeats: Bool { self == .next || self == .previous }
}

/// Gmail's own keys (support.google.com/mail/answer/6594, fetched 2026-10-14) for everything Farnsworth
/// does. Left out on purpose (design doc): `m` Mute and `b` Snooze (not built), `l` Label as (no label
/// picker), `g`/`*` sequences and `x` (no prefix state, no cursor apart from the selection). Those and
/// Gmail's other unimplemented keys are `reserved`: swallowed, never passed to type-select.
///
/// ONE table: the matcher and the help window both read `bindings`, so they cannot disagree.
enum GmailKeymap {
    /// `token` is what `token(...)` produces: a lowercase letter, prefixed "⇧" when Shift was held, or
    /// the produced character for anything that is not a letter.
    private struct Binding {
        let token: String
        let display: String
        let action: KeyAction
    }

    private static let bindings: [Binding] = [
        .init(token: "c", display: "c", action: .compose),
        .init(token: "r", display: "r", action: .reply),
        .init(token: "a", display: "a", action: .replyAll),
        .init(token: "f", display: "f", action: .forward),
        .init(token: "e", display: "e", action: .archive),
        .init(token: "#", display: "#", action: .trash),
        .init(token: "!", display: "!", action: .spam),
        .init(token: "s", display: "s", action: .toggleStar),
        .init(token: "⇧i", display: "⇧I", action: .markRead),
        .init(token: "⇧u", display: "⇧U", action: .markUnread),
        .init(token: "+", display: "+", action: .markImportant),
        .init(token: "=", display: "=", action: .markImportant),
        .init(token: "-", display: "-", action: .markNotImportant),
        .init(token: "v", display: "v", action: .moveTo),
        .init(token: "/", display: "/", action: .search),
        .init(token: "j", display: "j", action: .next),
        .init(token: "k", display: "k", action: .previous),
        .init(token: "u", display: "u", action: .backToList),
        .init(token: ";", display: ";", action: .expandAll),
        .init(token: ":", display: ":", action: .collapseAll),
        .init(token: "z", display: "z", action: .undo),
        .init(token: "?", display: "?", action: .showShortcuts),
    ]

    private static let byToken: [String: KeyAction] =
        Dictionary(uniqueKeysWithValues: bindings.map { ($0.token, $0.action) })

    /// Gmail keys Farnsworth deliberately does not implement, in the same token scheme (final review,
    /// 2026-10-14). The router swallows them: passed on, a Gmail user's `x` or `m` reached the list's
    /// type-select, which can jump to and open another message, marking it read. Not in the help window.
    private static let reserved: Set<String> = [
        "x", "m", "b", "l", "g", "o", "n", "p", "d", "q", "y",
        "*", "[", "]", "_", "`", "~", ".", ",",
        "⇧r", "⇧a", "⇧f", "⇧n", "⇧t",
    ]

    /// Letters compare by the base key, lowercased, with Shift read from the flags and Caps Lock
    /// ignored, so Caps Lock plus `e` still archives. Anything else matches the PRODUCED character, so
    /// `#` and `+` follow the user's layout (Shift-3 on a US keyboard, a key of its own on a German one).
    /// Any modifier other than Shift means the key belongs to the menus: no token.
    private static func token(characters: String?, charactersIgnoringModifiers: String?,
                              modifiers: NSEvent.ModifierFlags) -> String? {
        let mods = modifiers.intersection(.deviceIndependentFlagsMask).subtracting(.capsLock)
        guard mods.isSubset(of: .shift) else { return nil }
        if let base = charactersIgnoringModifiers?.lowercased(), base.count == 1,
           let scalar = base.unicodeScalars.first, ("a"..."z").contains(scalar) {
            return (mods.contains(.shift) ? "⇧" : "") + base
        }
        guard let produced = characters, produced.count == 1 else { return nil }
        return produced
    }

    static func action(characters: String?, charactersIgnoringModifiers: String?,
                       modifiers: NSEvent.ModifierFlags, isARepeat: Bool) -> KeyAction? {
        guard let token = token(characters: characters, charactersIgnoringModifiers: charactersIgnoringModifiers,
                                modifiers: modifiers),
              let action = byToken[token] else { return nil }
        if isARepeat && !action.repeats { return nil }
        return action
    }

    static func action(for event: NSEvent) -> KeyAction? {
        action(characters: event.characters, charactersIgnoringModifiers: event.charactersIgnoringModifiers,
               modifiers: event.modifierFlags, isARepeat: event.isARepeat)
    }

    /// Whether this key HAS a shortcut, repeat or not. The router swallows every bound key, including
    /// the auto-repeats `action(for:)` refuses, so a held `e` archives once and its repeats reach
    /// neither the list's type-select nor WebKit. The repeat rule itself stays in `action`.
    static func binding(for event: NSEvent) -> KeyAction? {
        action(characters: event.characters, charactersIgnoringModifiers: event.charactersIgnoringModifiers,
               modifiers: event.modifierFlags, isARepeat: false)
    }

    /// Whether this key is a Gmail key Farnsworth does not implement (`reserved`). Never also bound.
    static func isReserved(characters: String?, charactersIgnoringModifiers: String?,
                           modifiers: NSEvent.ModifierFlags) -> Bool {
        guard let token = token(characters: characters, charactersIgnoringModifiers: charactersIgnoringModifiers,
                                modifiers: modifiers) else { return false }
        return reserved.contains(token)
    }

    static func isReserved(_ event: NSEvent) -> Bool {
        isReserved(characters: event.characters, charactersIgnoringModifiers: event.charactersIgnoringModifiers,
                   modifiers: event.modifierFlags)
    }

    /// One row per action, keys joined in table order ("+ or ="), for the help window.
    struct HelpRow: Hashable {
        let keys: String
        let action: KeyAction
    }

    static var helpRows: [HelpRow] {
        var order: [KeyAction] = []
        var keys: [KeyAction: [String]] = [:]
        for b in bindings {
            if keys[b.action] == nil { order.append(b.action) }
            keys[b.action, default: []].append(b.display)
        }
        return order.map { HelpRow(keys: keys[$0]!.joined(separator: " or "), action: $0) }
    }
}
