import XCTest
@testable import FarnsworthUI

final class SyncSchedulePolicyTests: XCTestCase {
    func testIntervalsPerActivity() {
        XCTAssertEqual(SyncSchedulePolicy.interval(for: .active), .seconds(15))
        XCTAssertEqual(SyncSchedulePolicy.interval(for: .inactive), .seconds(60))
        XCTAssertNil(SyncSchedulePolicy.interval(for: .asleep))   // paused
    }
}
