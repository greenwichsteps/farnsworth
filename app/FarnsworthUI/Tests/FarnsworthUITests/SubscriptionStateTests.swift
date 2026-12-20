import XCTest
@testable import FarnsworthUI

final class SubscriptionStateTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let day: TimeInterval = 86_400

    private func ent(_ kind: Entitlement.Kind, through: Date) -> Entitlement {
        Entitlement(kind: kind, deviceId: "d", through: through, issued: now - day)
    }

    private func state(_ e: Entitlement?, used: Bool = false, failed: Bool = false) -> SubscriptionState {
        SubscriptionState.current(entitlement: e, trialUsed: used, now: now, lastRefreshFailed: failed)
    }

    func testNone() {
        XCTAssertEqual(state(nil), .none(trialUsed: false))
        XCTAssertEqual(state(nil, used: true), .none(trialUsed: true))
    }

    func testTrialDaysLeft() {
        for (days, shown) in [(14.0, 14), (3.0, 3), (1.0, 1), (1.2, 2), (0.01, 1)] {
            let through = now + days * day
            XCTAssertEqual(state(ent(.trial, through: through)), .trial(daysLeft: shown, through: through), "\(days)")
        }
    }

    func testTrialEnded() {
        XCTAssertEqual(state(ent(.trial, through: now - 1), used: true), .none(trialUsed: true))
        XCTAssertEqual(state(ent(.trial, through: now), used: true), .none(trialUsed: true))
    }

    func testSubscription() {
        let through = now + 100 * day
        XCTAssertEqual(state(ent(.subscription, through: through)), .subscribed(through: through))
    }

    func testEndedWhileRefreshFailingStillCountsWithinSevenDays() {
        let through = now - 6 * day
        XCTAssertEqual(state(ent(.subscription, through: through), failed: true), .subscribed(through: through))
        let trialThrough = now - 6 * day
        XCTAssertEqual(state(ent(.trial, through: trialThrough), failed: true), .trial(daysLeft: 1, through: trialThrough))
    }

    func testEndedBeyondSevenDaysIsNoneEvenWhenFailing() {
        XCTAssertEqual(state(ent(.subscription, through: now - 8 * day), used: true, failed: true), .none(trialUsed: true))
    }

    func testEndedWithRefreshSucceedingIsNoneAtOnce() {
        XCTAssertEqual(state(ent(.subscription, through: now - 1), failed: false), .none(trialUsed: false))
    }
}
