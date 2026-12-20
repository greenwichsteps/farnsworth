import XCTest
@testable import Compose

final class Base64URLTests: XCTestCase {
    func testBase64URLIsWebSafeAndUnpadded() {
        // 0xFB 0xFF encodes to "+/8=" in standard base64 → "-_8" web-safe, unpadded.
        let s = Data([0xFB, 0xFF]).base64URLEncodedString()
        XCTAssertEqual(s, "-_8")
        XCTAssertFalse(s.contains("="))
    }
}
