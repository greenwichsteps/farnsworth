import Foundation

/// What Block and Unblock act on (GRE-577), captured WITH its caption where the menu is built: the
/// `SpamAction` rule, so a menu drawn before the cache changed still does what it said.
public enum BlockSenderAction: Equatable, Sendable {
    case block(address: String, accountId: String)
    case unblock(address: String, accountId: String)

    public var title: String {
        switch self {
        case .block(let address, _): return "Block \"\(address)\"…"
        case .unblock(let address, _): return "Unblock \"\(address)\""
        }
    }
}

/// One Block confirmation: the address and the account whose Gmail gets the filter.
public struct BlockRequest: Equatable, Sendable, Identifiable {
    public let address: String
    public let accountId: String
    public var id: String { accountId + "\u{0}" + address }
    public init(address: String, accountId: String) { self.address = address; self.accountId = accountId }
}

/// Which senders each account blocks, as last read from its Gmail filters (GRE-577).
///
/// **A presentation cache, never the record (A-001).** The blocks ARE the filters in Gmail; this only
/// decides whether a menu reads Block or Unblock without a network call while it draws. Block and
/// Unblock each list Gmail's filters again before writing, so a stale entry here can cost a caption,
/// never a duplicate filter or a wrong deletion.
///
/// Per account: when the next read is due (`freshFor` after a good read, `retryAfterFailure` after a
/// failed one, now after an invalidation or a cancelled read), whether a read is in flight, and a
/// generation that every direct write bumps, so a read that STARTED before a block or unblock cannot
/// land afterwards and put the old answer back.
@MainActor
@Observable
public final class BlockedSenders {
    /// How long a good read stays fresh before a shown conversation asks Gmail again.
    static let freshFor: TimeInterval = 5 * 60
    /// How soon a failed read is tried again (controller review I1): a failure is not news for five
    /// minutes, and an Unblock hidden that long reads as a bug.
    static let retryAfterFailure: TimeInterval = 30

    private var byAccount: [String: Set<String>] = [:]
    @ObservationIgnored private var nextReadAt: [String: Date] = [:]
    @ObservationIgnored private var reading: Set<String> = []
    @ObservationIgnored private var generation: [String: Int] = [:]

    /// How one read ended.
    enum ReadResult {
        case listed([MailFilterSpec])
        case failed
        /// Never stamps a time: a read that did not finish says nothing about Gmail.
        case cancelled
    }

    /// A claimed read: which account, and the generation it started under.
    struct ReadToken { let accountId: String; let generation: Int }

    public init() {}

    public func isBlocked(_ address: String, accountId: String) -> Bool {
        byAccount[accountId]?.contains(address.lowercased()) ?? false
    }

    /// Replace an account's set with what `filters` (one fresh list, made by Block or Unblock itself)
    /// says. Bumps the generation, so a background read already in flight is discarded.
    func record(_ filters: [MailFilterSpec], accountId: String, at date: Date) {
        generation[accountId, default: 0] += 1
        byAccount[accountId] = Set(filters.compactMap(BlockFilter.address(of:)))
        nextReadAt[accountId] = date.addingTimeInterval(Self.freshFor)
    }

    func insert(_ address: String, accountId: String) {
        generation[accountId, default: 0] += 1
        byAccount[accountId, default: []].insert(address.lowercased())
    }

    /// The filters changed somewhere this cache did not see (Settings > Filters, review M5): the next
    /// refresh reads Gmail again, and a read already in flight is discarded.
    func invalidate(accountId: String) {
        generation[accountId, default: 0] += 1
        nextReadAt[accountId] = nil
    }

    /// Claims a read when one is due and none is in flight.
    func beginReadIfDue(accountId: String, now: Date) -> ReadToken? {
        guard !reading.contains(accountId) else { return nil }
        if let due = nextReadAt[accountId], now < due { return nil }
        reading.insert(accountId)
        return ReadToken(accountId: accountId, generation: generation[accountId, default: 0])
    }

    func finishRead(_ token: ReadToken, _ result: ReadResult, at date: Date) {
        reading.remove(token.accountId)
        guard generation[token.accountId, default: 0] == token.generation else { return }
        switch result {
        case .listed(let filters):
            byAccount[token.accountId] = Set(filters.compactMap(BlockFilter.address(of:)))
            nextReadAt[token.accountId] = date.addingTimeInterval(Self.freshFor)
        case .failed:
            nextReadAt[token.accountId] = date.addingTimeInterval(Self.retryAfterFailure)
        case .cancelled:
            break
        }
    }
}
