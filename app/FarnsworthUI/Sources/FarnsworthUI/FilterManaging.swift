import Foundation

/// Seam for Gmail's server-side filters (GRE-203's UI half). The app injects a live implementation
/// wrapping the foundation `FilterManager`; `FarnsworthUI` stays `MailStore`-only, which is why
/// `MailFilterSpec` below exists rather than `GmailSync.MailFilter` crossing the wall.
///
/// Filters are fetched on demand and never stored: there is no `filter` table, because a filter is
/// not mail and nothing local needs to query one (GRE-203's own decision, July).
///
/// **Every method takes the account (GRE-511 Task 2)**, the same reasoning as `LabelManaging`: a
/// filter id and the label ids it names are only meaningful within one mailbox. `list(accountId:)`
/// stamps every `MailFilterSpec` it returns with that account, so an edit or delete goes back to the
/// account the filter actually came from.
public protocol FilterManaging: Sendable {
    func list(accountId: String) async throws -> [MailFilterSpec]
    func create(_ filter: MailFilterSpec, accountId: String) async throws
    /// Gmail has no update endpoint, so the foundation creates the replacement and then deletes the
    /// old id. Non-atomic by necessity: a failed delete leaves a visible duplicate, which is
    /// recoverable, rather than losing the filter.
    func edit(id: String, accountId: String, to filter: MailFilterSpec) async throws
    func delete(id: String, accountId: String) async throws
}

public struct NoFilterManaging: FilterManaging {
    public init() {}
    public func list(accountId: String) async throws -> [MailFilterSpec] { [] }
    public func create(_ filter: MailFilterSpec, accountId: String) async throws {}
    public func edit(id: String, accountId: String, to filter: MailFilterSpec) async throws {}
    public func delete(id: String, accountId: String) async throws {}
}

/// One Gmail filter, as the UI holds it.
public struct MailFilterSpec: Sendable, Equatable, Identifiable {
    /// Which account this filter belongs to (GRE-511 Task 2). `list(accountId:)` stamps it on every
    /// filter it returns, so a filter listed from one account and later saved or deleted goes back to
    /// THAT account, even if the Settings picker has since moved elsewhere. No default: a filter with
    /// no account is not a real filter, only a bug waiting to write to the wrong mailbox.
    public var accountId: String
    /// Gmail's id. Nil for a filter being composed.
    public var id: String?
    public var from: String
    public var to: String
    public var subject: String
    /// Gmail's own search syntax, which its own filter UI calls "Has the words".
    public var hasWords: String
    public var doesNotHave: String
    public var hasAttachment: Bool
    public var addLabelIds: [String]
    public var removeLabelIds: [String]

    /// Everything this pane does not edit, carried through a round trip untouched.
    ///
    /// The same bargain the vacation responder strikes with its HTML body: a filter made in Gmail web
    /// can forward to an address, match on size, or exclude chats, and none of those are worth an
    /// editor here. Dropping them on save would silently rewrite a filter the user did not mean to
    /// change, so they are preserved and the pane says the filter has them.
    public var forward: String?
    public var excludeChats: Bool?
    public var size: Int?
    public var sizeComparison: String?
    /// Actions Gmail sent that its API does not model ("Send template" is one), by key name. Carried so
    /// GRE-577's block recognition can refuse a filter that does more than it can see, and so the
    /// foundation's `edit` guard sees them (before GRE-577 the mapping dropped them, and that guard
    /// could never fire from Settings).
    public var unreproducible: [String]

    public init(accountId: String, id: String? = nil, from: String = "", to: String = "", subject: String = "",
                hasWords: String = "", doesNotHave: String = "", hasAttachment: Bool = false,
                addLabelIds: [String] = [], removeLabelIds: [String] = [],
                forward: String? = nil, excludeChats: Bool? = nil,
                size: Int? = nil, sizeComparison: String? = nil, unreproducible: [String] = []) {
        self.accountId = accountId
        self.id = id
        self.from = from
        self.to = to
        self.subject = subject
        self.hasWords = hasWords
        self.doesNotHave = doesNotHave
        self.hasAttachment = hasAttachment
        self.addLabelIds = addLabelIds
        self.removeLabelIds = removeLabelIds
        self.forward = forward
        self.excludeChats = excludeChats
        self.size = size
        self.sizeComparison = sizeComparison
        self.unreproducible = unreproducible
    }

    /// Whether this filter carries anything the pane cannot edit, so it can say so rather than
    /// quietly round-tripping it.
    public var hasSettingsMadeInGmail: Bool {
        forward != nil || size != nil || excludeChats == true || !unreproducible.isEmpty
            || userLabelIds.count > 1 || addLabelIds.contains { Self.categoryNames[$0] != nil }
            || removeLabelIds.contains { id in !FilterAction.allCases.contains { $0.removes == id } }
    }

    /// Gmail's "Categorize as", which it stores as one more added label.
    static let categoryNames = ["CATEGORY_PERSONAL": "Primary", "CATEGORY_SOCIAL": "Social",
                                "CATEGORY_PROMOTIONS": "Promotions", "CATEGORY_UPDATES": "Updates",
                                "CATEGORY_FORUMS": "Forums"]

    /// The user labels this filter applies: what is left once Gmail's own ids are set aside. SPAM is none
    /// either (GRE-577): a filter made in Gmail web can add it.
    var userLabelIds: [String] {
        let system = Set(FilterAction.allCases.compactMap(\.adds) + FilterAction.allCases.compactMap(\.removes))
        return addLabelIds.filter { !system.contains($0) && Self.categoryNames[$0] == nil }
    }

    /// The one label the editor's "Apply label" shows. Gmail's own form offers one too.
    public var appliedLabelId: String? { userLabelIds.first }

    /// Replaces ONLY the label the editor shows, and nil removes it. Every other id stays: a category and
    /// a second user label are nowhere on that form, so it must not delete them from Gmail.
    public func settingAppliedLabel(_ newId: String?) -> MailFilterSpec {
        var out = self
        let shown = appliedLabelId
        out.addLabelIds.removeAll { $0 == shown || $0 == newId }
        if let newId { out.addLabelIds.insert(newId, at: 0) }
        return out
    }

    /// Whether this pane can edit the filter at all (GRE-577 review I2). Not when Gmail sent an action
    /// its API does not model: an edit is a rebuild, the rebuild would drop that action, and the
    /// foundation refuses it, so offering Edit… would only throw away what the user typed.
    public var isEditableHere: Bool { unreproducible.isEmpty }

    /// Gmail refuses a filter with no criteria, and one with no action does nothing. Checked here so
    /// the Save button can be honest rather than the user meeting a 400.
    public var isComplete: Bool {
        let matchesSomething = !from.trimmed.isEmpty || !to.trimmed.isEmpty || !subject.trimmed.isEmpty
            || !hasWords.trimmed.isEmpty || !doesNotHave.trimmed.isEmpty || hasAttachment || size != nil
        let doesSomething = !addLabelIds.isEmpty || !removeLabelIds.isEmpty || forward != nil
        return matchesSomething && doesSomething
    }
}

/// The handful of actions Gmail's own filter UI offers as checkboxes, expressed as the label ids
/// Gmail actually stores.
///
/// Gmail's filter actions ARE label writes: "Skip the Inbox" is `removeLabelIds: ["INBOX"]`, "Mark as
/// read" is `removeLabelIds: ["UNREAD"]`, "Star it" is `addLabelIds: ["STARRED"]`. Naming that here
/// keeps the pane from reimplementing the mapping at each checkbox, and keeps it testable.
public enum FilterAction: String, CaseIterable, Identifiable, Sendable {
    case skipInbox, markRead, star, markImportant, neverSpam, trash

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .skipInbox: return "Skip the Inbox"
        case .markRead: return "Mark as read"
        case .star: return "Star it"
        case .markImportant: return "Always mark as important"
        case .neverSpam: return "Never send it to Spam"
        case .trash: return "Delete it"
        }
    }

    /// The label id this action adds, and the one it removes.
    var adds: String? {
        switch self {
        case .star: return "STARRED"
        case .markImportant: return "IMPORTANT"
        case .trash: return "TRASH"
        case .skipInbox, .markRead, .neverSpam: return nil
        }
    }
    var removes: String? {
        switch self {
        case .skipInbox: return "INBOX"
        case .markRead: return "UNREAD"
        case .neverSpam: return "SPAM"
        case .star, .markImportant, .trash: return nil
        }
    }

    public func isOn(in spec: MailFilterSpec) -> Bool {
        if let adds { return spec.addLabelIds.contains(adds) }
        if let removes { return spec.removeLabelIds.contains(removes) }
        return false
    }

    /// Returns the spec with this action turned on or off, leaving every other label alone — a filter
    /// can add a user label and skip the Inbox at once, so these lists are never replaced wholesale.
    public func set(_ on: Bool, in spec: MailFilterSpec) -> MailFilterSpec {
        var out = spec
        if let adds {
            out.addLabelIds = on ? Array(Set(out.addLabelIds + [adds])) : out.addLabelIds.filter { $0 != adds }
            // "Always important" replaces Gmail's "Never mark it as important" rather than contradicting it.
            if on { out.removeLabelIds.removeAll { $0 == adds } }
        }
        if let removes {
            out.removeLabelIds = on ? Array(Set(out.removeLabelIds + [removes]))
                                    : out.removeLabelIds.filter { $0 != removes }
        }
        return out
    }
}

private extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}
