import Foundation

/// What the mailbox tells Spotlight when mail is opened (GRE-784).
///
/// Spotlight ranks an app's results by match quality and by use: an item's `lastUsedDate` is the use
/// signal Apple's guidance names (WWDC24, "Support semantic search with Core Spotlight"). Apple Mail
/// reports years of it; with none from Farnsworth, Mail's copy of a message ranked first and ours sat
/// under the Farnsworth tab (live, 2026-12-21). A seam like `SpotlightIndexing`, so no test writes the
/// real index; `SpotlightIndexer` is the live one.
public protocol SpotlightUsageRecording: Sendable {
    /// `target` was opened in the reading pane.
    func opened(_ target: MailTarget) async
}

/// Records nothing: previews, tests that do not ask, and a session with no Spotlight indexer.
public struct NoSpotlightUsage: SpotlightUsageRecording {
    public init() {}
    public func opened(_ target: MailTarget) async {}
}

/// When each message was last opened, by Spotlight identifier: the newest `limit` only.
///
/// Kept beside `SpotlightIndexState` rather than only in Spotlight because the indexer rewrites a whole
/// item whenever its message changes, and opening a message marks it read, which is such a change: a
/// date set on Spotlight's side alone would be gone a moment later. Every write folds this in instead.
/// A fact about this Mac's Spotlight, never about the mail (A-001), so it is forgotten with the index
/// when the switch goes off.
struct SpotlightUsage: Codable, Equatable {
    static let storageKey = "spotlightLastUsed"
    /// Enough to cover what anyone reopens; ranking by use matters for recent mail.
    static let limit = 1000

    private var dates: [String: Date] = [:]

    var count: Int { dates.count }

    func lastUsed(_ identifier: String) -> Date? { dates[identifier] }

    mutating func record(_ identifier: String, at date: Date) {
        dates[identifier] = date
        guard dates.count > Self.limit else { return }
        // The oldest go. Sorting is fine: this runs once per opened conversation, on a few thousand entries.
        for (id, _) in dates.sorted(by: { $0.value < $1.value }).prefix(dates.count - Self.limit) {
            dates[id] = nil
        }
    }

    static func load(_ storage: SpotlightStateStorage) -> SpotlightUsage {
        guard let data = storage.defaults.data(forKey: storageKey),
              let usage = try? JSONDecoder().decode(SpotlightUsage.self, from: data) else { return SpotlightUsage() }
        return usage
    }

    func save(_ storage: SpotlightStateStorage) {
        if let data = try? JSONEncoder().encode(self) { storage.defaults.set(data, forKey: Self.storageKey) }
    }

    static func forget(_ storage: SpotlightStateStorage) {
        storage.defaults.removeObject(forKey: storageKey)
    }
}
