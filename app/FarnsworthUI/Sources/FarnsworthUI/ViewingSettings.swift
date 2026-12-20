import Foundation

/// Settings > Viewing > After archive or delete (founder, 2026-12-01).
/// Which row opens when the open message leaves the list. Presentation state on this Mac (A-001).
public enum NextSelection: String, CaseIterable, Identifiable, Sendable {
    /// The row below, else the row above when the last rows went: what the app always did.
    case below
    /// The row above, else the row below when the first rows went.
    case above
    /// Nothing opens; the pane empties.
    case none

    /// The `@AppStorage` key. Renaming it would silently reset every user's choice, so a test pins it.
    public static let storageKey = "nextSelection"
    public static let defaultValue = NextSelection.below

    /// What the user chose, read straight from the defaults `@AppStorage` writes.
    public static var stored: NextSelection {
        UserDefaults.standard.string(forKey: storageKey).flatMap(NextSelection.init(rawValue:)) ?? defaultValue
    }

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .below: "Open the one below"
        case .above: "Open the one above"
        case .none: "Open nothing"
        }
    }
}

/// Settings > Viewing > Conversation order (founder, 2026-12-01, parity with other Mac mail apps). Only the order the
/// pane DRAWS: `ReadingPaneModel.messages` stays oldest first, so Reply and the list row's Reply still
/// answer the newest message whichever end is on top.
public enum ConversationOrder: String, CaseIterable, Identifiable, Sendable {
    /// Gmail's order, and what the app always did.
    case oldestFirst
    case newestFirst

    public static let storageKey = "conversationOrder"
    public static let defaultValue = ConversationOrder.oldestFirst

    public static var stored: ConversationOrder {
        UserDefaults.standard.string(forKey: storageKey).flatMap(ConversationOrder.init(rawValue:)) ?? defaultValue
    }

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .oldestFirst: "Oldest to newest"
        case .newestFirst: "Newest to oldest"
        }
    }
}
