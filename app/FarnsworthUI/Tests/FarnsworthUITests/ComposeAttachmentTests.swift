import XCTest
@testable import FarnsworthUI

final class ComposeAttachmentTests: XCTestCase {
    func testHoldsFilenameMimeAndData() {
        let a = ComposeAttachment(filename: "report.pdf", mimeType: "application/pdf",
                                  data: Data([1, 2, 3]))
        XCTAssertEqual(a.filename, "report.pdf")
        XCTAssertEqual(a.mimeType, "application/pdf")
        XCTAssertEqual(a.data, Data([1, 2, 3]))
    }

    func testDistinctInstancesHaveDistinctIDs() {
        let a = ComposeAttachment(filename: "x", mimeType: "text/plain", data: Data())
        let b = ComposeAttachment(filename: "x", mimeType: "text/plain", data: Data())
        XCTAssertNotEqual(a.id, b.id)   // default UUID() gives each its own identity
        XCTAssertNotEqual(a, b)         // Equatable includes id
    }
}
