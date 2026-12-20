import XCTest
@testable import GmailSync

final class ReconcilerTests: XCTestCase {
    func testDiff() {
        XCTAssertEqual(Reconciler.diff(local: ["a"], server: ["a", "b"]).missing, 1)
        XCTAssertEqual(Reconciler.diff(local: ["a", "b"], server: ["a"]).extra, 1)
        let clean = Reconciler.diff(local: ["a"], server: ["a"])
        XCTAssertEqual(clean.missing, 0); XCTAssertEqual(clean.extra, 0)
    }
}
