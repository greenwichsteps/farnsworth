import MailStore

/// One person on a message: the name shown, and the address acted on (GRE-483).
///
/// Replaces the bare `[String]` of names that `ReadingMessage.to/cc/bcc` used to carry. A name alone
/// could be rendered but not copied, replied to or searched for, which is exactly what the recipient
/// tokens need.
public struct Person: Identifiable, Equatable, Sendable {
    /// The address, which is what identifies a person here. Two entries can share a display name.
    public var id: String { address }
    public let name: String
    /// As written, never normalised: see `DisplayName.addressAsWritten`.
    public let address: String

    public init(name: String, address: String) {
        self.name = name
        self.address = address
    }
}

/// How many recipient tokens a collapsed header shows.
enum RecipientDisplay {
    /// Roughly two lines of tokens at a usual pane width. A count rather than a measured height on
    /// purpose: the wrapping depends on name lengths and the live width, so a measured cap would make
    /// the number of visible recipients jump around as the window resizes.
    static let collapsedLimit = 5

    /// Splits a recipient list into what to show and how many remain.
    ///
    /// One over the limit is shown rather than hidden: a "+1 more" control takes about as much room as
    /// the token it replaces, so hiding a single recipient costs a click and saves nothing.
    static func split(_ people: [Person], expanded: Bool) -> (shown: [Person], hidden: Int) {
        guard !expanded, people.count > collapsedLimit + 1 else { return (people, 0) }
        return (Array(people.prefix(collapsedLimit)), people.count - collapsedLimit)
    }

    /// Whether the name at `index` is followed by a comma, as another Mac mail app writes a recipient list
    /// (founder, 2026-12-07): every name but the last, and the last one shown when "+N more" follows.
    static func takesComma(at index: Int, shown: Int, hidden: Int) -> Bool {
        index < shown - 1 || hidden > 0
    }
}
