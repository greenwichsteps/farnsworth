/// Whether the list shows conversations or single messages (GRE-448 §5.1).
///
/// A Farnsworth preference, not a Gmail setting: Gmail's API has no conversation-view setting, so the
/// choice does not follow the account. That makes it presentation state, which A-001 allows on the client.
public enum ListMode: Sendable {
    case conversations
    case messages

    /// The `@AppStorage` key. Renaming it would silently reset every user's choice, so a test pins it.
    public static let storageKey = "organizeByConversation"

    /// Threaded unless the user turns it off, as in Gmail.
    public static let organizeByConversationDefault = true

    /// The stored Bool is Settings' own wording, "Organize by conversation".
    public init(organizeByConversation: Bool) {
        self = organizeByConversation ? .conversations : .messages
    }

    /// The reading pane's empty state, named for what the list holds (GRE-448 §8.3).
    public var readingPanePrompt: String {
        switch self {
        case .conversations: return "Select a conversation"
        case .messages: return "Select a message"
        }
    }
}
