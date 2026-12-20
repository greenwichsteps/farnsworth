import Foundation

/// Per account, which of Gmail's category tabs are split OUT of its Inbox (GRE-384).
///
/// Built from the account rows at the moment it is needed (`MailStore.inboxSplit()`), never cached:
/// the `account` table is the one owner of these choices, and Settings writes it.
///
/// An account appears here only with `categorizedInbox` on AND at least one tab ticked; on with nothing
/// ticked hides nothing, so it is the same as off. `.primary` never appears: it is what remains of the
/// Inbox, not a tab that can be split out of it.
public struct InboxSplit: Sendable, Equatable {
    /// Account id to the tabs hidden from that account's Inbox. Never holds an empty set.
    public let splitOut: [String: Set<MailCategory>]

    public init(splitOut: [String: Set<MailCategory>]) {
        self.splitOut = splitOut.mapValues { $0.subtracting([.primary]) }.filter { !$0.value.isEmpty }
    }

    public init(accounts: [Account]) {
        var map: [String: Set<MailCategory>] = [:]
        for account in accounts where account.categorizedInbox {
            map[account.id] = account.splitCategories
        }
        self.init(splitOut: map)
    }

    public static let unsplit = InboxSplit(splitOut: [:])

    /// Whether any account in scope hides anything from its Inbox. False means every Inbox query and
    /// badge is exactly the plain `INBOX` label, which is how the unsplit path stays unchanged.
    public func isSplit(in scope: Set<String>) -> Bool {
        scope.contains { splitOut[$0] != nil }
    }

    /// The category rows the sidebar shows: the union of tabs over the accounts in scope, in Gmail's
    /// tab order. Empty when nothing in scope is split, which is how the rows go away.
    public func categories(in scope: Set<String>) -> [MailCategory] {
        let union = scope.reduce(into: Set<MailCategory>()) { $0.formUnion(splitOut[$1] ?? []) }
        return MailCategory.splittable.filter(union.contains)
    }

    /// The accounts a tab's list draws from: only those in scope that split it out. An account that
    /// keeps that tab in its Inbox shows that mail there, and must not show it a second time here.
    public func accounts(showing category: MailCategory, in scope: Set<String>) -> Set<String> {
        scope.filter { splitOut[$0]?.contains(category) == true }
    }
}
