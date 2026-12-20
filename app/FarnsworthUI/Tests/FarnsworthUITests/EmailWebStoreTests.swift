import XCTest
import WebKit
@testable import FarnsworthUI

@MainActor
final class EmailWebStoreTests: XCTestCase {
    /// GRE-188 ruling T7-1. Remote images only began making real requests with this slice, so a
    /// persistent store would let a tracking pixel's cookie, ETag or HSTS entry outlive the launch
    /// and identify the user across every later allowed message.
    func testEmailContentUsesANonPersistentStore() {
        XCTAssertFalse(EmailWebStore.shared.isPersistent)
    }
}
