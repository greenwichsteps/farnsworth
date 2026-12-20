import XCTest
@testable import FarnsworthUI

/// The letter avatar (GRE-447 spec §9.1).
final class AvatarStyleTests: XCTestCase {
    func testTheInitialComesFromTheNameSkippingWhatIsNotALetter() {
        XCTAssertEqual(AvatarStyle.initial(name: "Doe, John", address: "j@x.com"), "D")
        XCTAssertEqual(AvatarStyle.initial(name: "\"quoted\"", address: "q@x.com"), "Q")
        XCTAssertEqual(AvatarStyle.initial(name: "123 Corp", address: "c@x.com"), "C")
        XCTAssertEqual(AvatarStyle.initial(name: "🎉 Party", address: "p@x.com"), "P")
        XCTAssertEqual(AvatarStyle.initial(name: "élodie", address: "e@x.com"), "É")
    }

    func testTheInitialFallsBackToTheAddressThenAQuestionMark() {
        XCTAssertEqual(AvatarStyle.initial(name: "", address: "zed@x.com"), "Z")
        XCTAssertEqual(AvatarStyle.initial(name: "", address: ""), "?")
    }

    func testTheColourIsPinnedForKnownAddresses() {
        // FNV-1a 32-bit: 3143697262 % 8 == 6 and 1121477345 % 8 == 1. If this fails, check whether the
        // hash was swapped for `hashValue`, which Swift randomises on every launch, re-colouring every
        // avatar each time the app opens while passing any single-run test.
        XCTAssertEqual(AvatarStyle.colorIndex(for: "jordan@example.com"), 6)
        XCTAssertEqual(AvatarStyle.colorIndex(for: "sam@example.com"), 1)
    }

    func testTheColourIgnoresAddressCase() {
        XCTAssertEqual(AvatarStyle.colorIndex(for: "Jordan@Example.COM"), 6)
    }

    func testEveryPaletteColourClearsAAAgainstTheWhiteInitial() {
        // Computed from the components, not trusted from the hex literals, so a recolour that breaks
        // contrast fails here naming the ratio.
        func linear(_ c: Double) -> Double { c <= 0.03928 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
        func luminance(_ c: DSColor) -> Double {
            0.2126 * linear(c.r) + 0.7152 * linear(c.g) + 0.0722 * linear(c.b)
        }
        XCTAssertEqual(AvatarStyle.palette.count, 8)
        for colour in AvatarStyle.palette {
            let ratio = 1.05 / (luminance(colour) + 0.05)
            XCTAssertGreaterThanOrEqual(ratio, 4.5, "\(colour) is only \(ratio):1 against white")
        }
    }
}
