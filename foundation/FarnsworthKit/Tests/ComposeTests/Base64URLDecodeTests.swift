import XCTest
@testable import Compose

final class Base64URLDecodeTests: XCTestCase {
    func testRoundTrip() {
        let bytes = Data([0x00, 0x01, 0xFB, 0xFF, 0xFE])
        let s = bytes.base64URLEncodedString()               // "-_8" style, unpadded
        XCTAssertEqual(Data(base64URLEncoded: s), bytes)     // decodes despite missing padding
    }
    func testDecodesUTF8Text() {
        let s = Data("Héllo ☕".utf8).base64URLEncodedString()
        XCTAssertEqual(Data(base64URLEncoded: s).map { String(decoding: $0, as: UTF8.self) }, "Héllo ☕")
    }
}
