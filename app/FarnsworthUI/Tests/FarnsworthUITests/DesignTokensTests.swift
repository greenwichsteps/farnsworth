import XCTest
@testable import FarnsworthUI

final class DesignTokensTests: XCTestCase {
    func testHexParsesToSRGBComponents() {
        let c = DSColor.hex("#3B3BD9")
        XCTAssertEqual(c.r, Double(0x3B) / 255, accuracy: 0.0001)
        XCTAssertEqual(c.g, Double(0x3B) / 255, accuracy: 0.0001)
        XCTAssertEqual(c.b, Double(0xD9) / 255, accuracy: 0.0001)
        XCTAssertEqual(c.a, 1.0, accuracy: 0.0001)
    }

    func testFarnsworthAccentRampBothThemes() {
        XCTAssertEqual(Palette.light.accent, .hex("#3B3BD9"))
        XCTAssertEqual(Palette.dark.accent, .hex("#8285F2"))
        // The forced flip: white on the lighter indigo is only 3.19:1, so dark on-accent is near-black.
        XCTAssertEqual(Palette.dark.onAccent, .hex("#121317"))
        XCTAssertEqual(Palette.light.onAccent, .hex("#FFFFFF"))
    }

    func testSpacingRampIsTheKitScale() {
        XCTAssertEqual(Space.s1, 4)
        XCTAssertEqual(Space.s5, 24)
        XCTAssertEqual(Space.s10, 64)
    }
}
