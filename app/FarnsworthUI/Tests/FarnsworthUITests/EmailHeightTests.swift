import XCTest
@testable import FarnsworthUI

final class EmailHeightTests: XCTestCase {
    /// GRE-188 ruling T7-2. The height is `document.body.scrollHeight` of untrusted sender HTML, and
    /// both writers (the document-end handler and the didFinish re-measure) clamp through here.
    func testTheHeightIsClampedBelowAndAbove() {
        // Below the floor.
        XCTAssertEqual(EmailHeight.clamped(0), 24)
        XCTAssertEqual(EmailHeight.clamped(-5_000), 24)
        // A normal measurement passes through untouched.
        XCTAssertEqual(EmailHeight.clamped(549), 549)
        // Above the ceiling, which is what stops a hostile message pushing the conversation away. The
        // final security review lowered it from 1,000,000, which is about 10,000 screens and let a
        // hostile message do most of that pushing anyway. 50,000 is still far taller than real mail.
        XCTAssertEqual(EmailHeight.clamped(50_001), 50_000)
        XCTAssertEqual(EmailHeight.clamped(9_999_999), 50_000)
        XCTAssertEqual(EmailHeight.clamped(.infinity), 50_000)
        // NaN is the case a clamp written the obvious way gets wrong: `max(.nan, 24)` is `.nan`.
        XCTAssertEqual(EmailHeight.clamped(.nan), 24)
        XCTAssertEqual(EmailHeight.clamped(-.infinity), 24)
    }
}
