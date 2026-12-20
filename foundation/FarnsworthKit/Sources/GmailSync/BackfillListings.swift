import Foundation

/// The backfill's most recent listing of an account's message ids, kept for a while so the pass after
/// an incomplete one does not list the whole mailbox again (2026-11-10 product review).
///
/// A pass that Gmail cut short (refused batches) ends incomplete, and the loop starts another a minute
/// later. Each pass used to begin by listing every id again: 271 requests for a 135k-message mailbox,
/// back to back, which is what crowded out opening an email and the new-mail check. Reusing a recent
/// listing loses nothing the backfill owes: it only fetches OLDER mail, new mail comes in through the
/// new-mail check, and an id deleted since the listing comes back from Gmail as gone.
///
/// In memory only: a relaunch lists afresh, once.
public actor BackfillListings {
    public static let shared = BackfillListings()

    /// How long a listing is reused. Past it a pass lists again, which also picks up anything a
    /// reopened backfill is owed.
    public static let reuse: Duration = .seconds(30 * 60)

    public struct Listing: Sendable, Equatable {
        public let ids: [String]
        /// When the listing started: a pass that uses it stamps completion against this moment, so a
        /// reopen after it still blocks the stamp (FR-I2).
        public let listedAt: Date
    }

    private var listings: [String: Listing] = [:]

    public init() {}

    public func recent(_ account: String, now: Date = Date(), maxAge: Duration = BackfillListings.reuse) -> Listing? {
        guard let listing = listings[account] else { return nil }
        let age = now.timeIntervalSince(listing.listedAt)
        return age >= 0 && age < Double(maxAge.components.seconds) ? listing : nil
    }

    public func keep(_ listing: Listing, for account: String) { listings[account] = listing }

    public func forget(_ account: String) { listings[account] = nil }
}
