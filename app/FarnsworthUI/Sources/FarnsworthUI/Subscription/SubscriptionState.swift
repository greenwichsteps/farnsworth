import Foundation

/// What the relay has said about selling the subscription (`OFFER_SUBSCRIPTION`), as the copy needs it.
enum SubscriptionOffer: Equatable {
    /// The relay has never answered on this Mac (a first launch while offline).
    case unknown
    /// Answered, not offered: the closed beta, before Google verifies Farnsworth.
    case closedBeta
    /// Answered, offered.
    case onSale
}

/// What the app shows and gates on, derived from the stored entitlement.
enum SubscriptionState: Equatable {
    case none(trialUsed: Bool)
    case trial(daysLeft: Int, through: Date)
    case subscribed(through: Date)

    /// How long an entitlement keeps working past `through` while the relay cannot be reached.
    static let offlineGrace: TimeInterval = 7 * 86_400

    /// An entitlement counts until `through`, and, only while refreshes fail, until `through` plus 7 days.
    /// When a refresh succeeded, the relay's answer is the truth, so an ended entitlement is none at once.
    /// `daysLeft` rounds up and is at least 1 while a trial still counts.
    static func current(entitlement: Entitlement?, trialUsed: Bool, now: Date, lastRefreshFailed: Bool) -> SubscriptionState {
        guard let entitlement else { return .none(trialUsed: trialUsed) }
        let deadline = lastRefreshFailed ? entitlement.through.addingTimeInterval(offlineGrace) : entitlement.through
        guard now < deadline else { return .none(trialUsed: trialUsed) }
        switch entitlement.kind {
        case .subscription:
            return .subscribed(through: entitlement.through)
        case .trial:
            let days = Int((entitlement.through.timeIntervalSince(now) / 86_400).rounded(.up))
            return .trial(daysLeft: max(1, days), through: entitlement.through)
        }
    }
}
